# frozen_string_literal: true

require 'rack/utils'

# Patron::Util.form_encode is meant to be Rack's build_nested_query, with three differences made
# on purpose: a space is "%20" rather than "+", nil is "k=" rather than a bare "k", and "~" stays
# as it is while "*" gets escaped - the way curl_easy_escape does it, which is what Patron used
# before. Everything else should come out the same, so Rack's own tests are carried over here.
describe "Patron::Util.form_encode", :unit do
  def encode(hash) = Patron::Util.form_encode(hash)

  # Rack's expectation, with its "+" for a space as Patron writes it. None of Rack's expectations
  # have a "+" that is not a space, or a "*" or a "~"
  def rack(expected) = expected.gsub("+", "%20")

  def assert_sets(expected, actual)
    expect(actual.split("&").to_set).to eq(expected.split("&").to_set)
  end

  # From rack/rack, test/spec_utils.rb at 96beb21 (MIT, Copyright (C) 2007-2021 Leah Neukirchen),
  # "escape correctly" and the tests after it, through each escaped value
  describe "escaping, from Rack" do
    def escape(value) = encode("k" => value).delete_prefix("k=")

    it "round trips binary data" do
      binary = [218, 0].pack("CC")
      expect(Patron::Session.unescape(escape(binary))).to eq(binary)
    end

    it "escapes correctly" do
      expect(escape("fo<o>bar")).to eq("fo%3Co%3Ebar")
      expect(escape("a space")).to eq(rack("a+space"))
      expect(escape("q1!2\"'w$5&7/z8)?\\")).to eq("q1%212%22%27w%245%267%2Fz8%29%3F%5C")
    end

    it "escapes correctly for multibyte characters" do
      matz_name = "\xE3\x81\xBE\xE3\x81\xA4\xE3\x82\x82\xE3\x81\xA8".unpack("a*")[0].force_encoding(Encoding::UTF_8)
      expect(escape(matz_name)).to eq("%E3%81%BE%E3%81%A4%E3%82%82%E3%81%A8")
      matz_name_sep = "\xE3\x81\xBE\xE3\x81\xA4 \xE3\x82\x82\xE3\x81\xA8".unpack("a*")[0].force_encoding(Encoding::UTF_8)
      expect(escape(matz_name_sep)).to eq(rack("%E3%81%BE%E3%81%A4+%E3%82%82%E3%81%A8"))
    end

    it "escapes objects that respond to to_s" do
      expect(escape(:id)).to eq("id")
    end

    it "escapes non-UTF8 strings" do
      expect(escape("ø".encode("ISO-8859-1"))).to eq("%F8")
    end

    it "escapes the bytes Rack and curl disagree on the way curl does" do
      expect(escape("*~")).to eq("%2A~")
      expect(Rack::Utils.escape("*~")).to eq("*%7E")
    end
  end

  # From rack/rack, test/spec_utils.rb at 96beb21, "build nested query strings correctly"
  describe "building, from Rack" do
    it "builds nested query strings correctly" do
      expect(encode("foo" => "")).to eq("foo=")
      expect(encode("foo" => "bar")).to eq("foo=bar")

      assert_sets "foo=1&bar=2", encode("foo" => "1", "bar" => "2")
      assert_sets "foo=1&bar=2", encode("foo" => 1, "bar" => 2)
      assert_sets rack("my+weird+field=q1%212%22%27w%245%267%2Fz8%29%3F"),
                  encode("my weird field" => "q1!2\"'w$5&7/z8)?")

      expect(encode("foo" => [""])).to eq("foo%5B%5D=")
      expect(encode("foo" => ["bar"])).to eq("foo%5B%5D=bar")
      expect(encode("foo" => [])).to eq("")
      expect(encode("foo" => {})).to eq("")
      expect(encode("foo" => "bar", "baz" => [])).to eq("foo=bar")
      expect(encode("foo" => "bar", "baz" => {})).to eq("foo=bar")

      expect(encode("foo" => "bar", "baz" => "")).to eq("foo=bar&baz=")
      expect(encode("foo" => ["1", "2"])).to eq("foo%5B%5D=1&foo%5B%5D=2")
      expect(encode("foo" => "bar", "baz" => ["1", "2", "3"])).to eq("foo=bar&baz%5B%5D=1&baz%5B%5D=2&baz%5B%5D=3")
      expect(encode("foo" => ["bar"], "baz" => ["1", "2", "3"])).to eq("foo%5B%5D=bar&baz%5B%5D=1&baz%5B%5D=2&baz%5B%5D=3")
      expect(encode("x" => { "y" => { "z" => "1" } })).to eq("x%5By%5D%5Bz%5D=1")
      expect(encode("x" => { "y" => { "z" => ["1"] } })).to eq("x%5By%5D%5Bz%5D%5B%5D=1")
      expect(encode("x" => { "y" => { "z" => ["1", "2"] } })).to eq("x%5By%5D%5Bz%5D%5B%5D=1&x%5By%5D%5Bz%5D%5B%5D=2")
      expect(encode("x" => { "y" => [{ "z" => "1" }] })).to eq("x%5By%5D%5B%5D%5Bz%5D=1")
      expect(encode("x" => { "y" => [{ "z" => ["1"] }] })).to eq("x%5By%5D%5B%5D%5Bz%5D%5B%5D=1")
      expect(encode("x" => { "y" => [{ "z" => "1", "w" => "2" }] })).to eq("x%5By%5D%5B%5D%5Bz%5D=1&x%5By%5D%5B%5D%5Bw%5D=2")
      expect(encode("x" => { "y" => [{ "v" => { "w" => "1" } }] })).to eq("x%5By%5D%5B%5D%5Bv%5D%5Bw%5D=1")
      expect(encode("x" => { "y" => [{ "z" => "1", "v" => { "w" => "2" } }] })).to eq("x%5By%5D%5B%5D%5Bz%5D=1&x%5By%5D%5B%5D%5Bv%5D%5Bw%5D=2")
      expect(encode("x" => { "y" => [{ "z" => "1" }, { "z" => "2" }] })).to eq("x%5By%5D%5B%5D%5Bz%5D=1&x%5By%5D%5B%5D%5Bz%5D=2")
      expect(encode("x" => { "y" => [{ "z" => "1", "w" => "a" }, { "z" => "2", "w" => "3" }] })).
        to eq("x%5By%5D%5B%5D%5Bz%5D=1&x%5By%5D%5B%5D%5Bw%5D=a&x%5By%5D%5B%5D%5Bz%5D=2&x%5By%5D%5B%5D%5Bw%5D=3")
      expect(encode("foo" => ["1", ["2"]])).to eq("foo%5B%5D=1&foo%5B%5D%5B%5D=2")

      # A nested hash is the same as string keys with brackets
      expect(encode("foo" => { "bar" => "baz" })).to eq(encode("foo[bar]" => "baz"))

      expect { encode("foo=bar") }.to raise_error(ArgumentError)
    end

    it "sends nil as an empty value where Rack sends a bare key" do
      expect(encode("foo" => nil)).to eq("foo=")
      expect(encode("foo" => [nil])).to eq("foo%5B%5D=")
      expect(encode("foo" => nil, "bar" => "")).to eq("foo=&bar=")
      expect(Rack::Utils.build_nested_query("foo" => nil, "bar" => "")).to eq("foo&bar=")
    end

    it "performs the inverse function of Rack's parse_nested_query" do
      [{ "bar" => "" },
       { "foo" => "bar", "baz" => "" },
       { "foo" => ["1", "2"] },
       { "foo" => "bar", "baz" => ["1", "2", "3"] },
       { "foo" => ["bar"], "baz" => ["1", "2", "3"] },
       { "x" => { "y" => { "z" => "1" } } },
       { "x" => { "y" => { "z" => ["1"] } } },
       { "x" => { "y" => { "z" => ["1", "2"] } } },
       { "x" => { "y" => [{ "z" => "1" }] } },
       { "x" => { "y" => [{ "z" => ["1"] }] } },
       { "x" => { "y" => [{ "z" => "1", "w" => "2" }] } },
       { "x" => { "y" => [{ "v" => { "w" => "1" } }] } },
       { "x" => { "y" => [{ "z" => "1", "v" => { "w" => "2" } }] } },
       { "x" => { "y" => [{ "z" => "1" }, { "z" => "2" }] } },
       { "x" => { "y" => [{ "z" => "1", "w" => "a" }, { "z" => "2", "w" => "3" }] } },
       { "foo" => ["1", ["2"]] }].each do |params|
        expect(Rack::Utils.parse_nested_query(encode(params))).to eq(params)
      end
    end
  end

  it "refuses a form that contains itself, rather than recurse until the stack runs out" do
    hash = { "a" => 1 }
    hash["b"] = { "c" => hash }
    expect { encode(hash) }.to raise_error(ArgumentError, /contains itself at b\[c\]/)
    array = [1]
    array << array
    expect { encode("x" => array) }.to raise_error(ArgumentError, /contains itself/)
  end

  it "encodes a Hash that appears twice, but not inside itself" do
    shared = { "v" => 1 }
    expect(encode("a" => shared, "b" => shared)).to eq("a%5Bv%5D=1&b%5Bv%5D=1")
  end

  it "nests keys in encodings that can not be concatenated" do
    form = { "ü" => { "\xFF".b => { "ø".encode("ISO-8859-1") => "x" } }, "k".encode("UTF-16LE") => "y" }
    expect(encode(form)).to eq("%C3%BC%5B%FF%5D%5B%F8%5D=x&k%00=y")
  end

  # Random forms, as nasty as can be made: bytes that mean something in a form, invalid UTF-8,
  # Strings in encodings that do not mix, Symbols and Integers as keys and values, deep nesting.
  # PATRON_FUZZ_ITERATIONS makes it go on for longer, PATRON_FUZZ_SEED repeats a failed run.
  describe "fuzzed" do
    ITERATIONS = Integer(ENV.fetch("PATRON_FUZZ_ITERATIONS", "300"))
    SEED = Integer(ENV.fetch("PATRON_FUZZ_SEED", Random.new_seed.to_s))
    NASTY = ["[", "]", "[]", "=", "&", "%", "%2", "%41", "+", " ", "~", "*", "\0", "\r\n", "#", "?", "é", "😀"].freeze
    ENCODINGS = [Encoding::UTF_8, Encoding::BINARY, Encoding::ISO_8859_1, Encoding::UTF_16LE, Encoding::Shift_JIS].freeze
    ESCAPE = /%(?<hex>[0-9A-F]{2})/
    LEGAL = /\A(?:[A-Za-z0-9\-._~&=]|%[0-9A-F]{2})*\z/

    def random_string(rng)
      bytes = Array.new(rng.rand(0..6)) do
        rng.rand < 0.5 ? NASTY.sample(random: rng).b : rng.bytes(rng.rand(1..3))
      end.join.b
      # A String in UTF-16 has to be whole code units to be interpolated into a key at all
      bytes << "\0" if bytes.bytesize.odd?
      bytes.force_encoding(ENCODINGS.sample(random: rng))
    end

    def random_scalar(rng)
      case rng.rand(10)
      when 0 then nil
      when 1 then rng.rand(-1000..1000)
      when 2 then random_string(rng).b.to_sym
      when 3 then true
      else random_string(rng)
      end
    end

    def random_key(rng)
      rng.rand < 0.2 ? rng.rand(100) : random_string(rng)
    end

    def random_form(rng, depth)
      return random_scalar(rng) if depth > 3 || rng.rand < 0.4
      if rng.rand < 0.6
        Array.new(rng.rand(0..3)) { [random_key(rng), random_form(rng, depth + 1)] }.to_h
      else
        Array.new(rng.rand(0..3)) { random_form(rng, depth + 1) }
      end
    end

    # The pairs a form should come to, worked out apart from Util.form_pairs: every leaf with the
    # bytes of its path of keys
    def expected_pairs(value, path = [], into = [])
      case value
      when Hash then value.each { |k, v| expected_pairs(v, path + [k.to_s.b], into) }
      when Array then value.each { |v| expected_pairs(v, path + [""], into) }
      else into << [path.first + path.drop(1).map { |part| "[#{part}]".b }.join.b, value.to_s.b]
      end
      into
    end

    def decode(encoded)
      return [] if encoded.empty?
      encoded.split("&", -1).map do |pair|
        key, value, *extra = pair.split("=", -1)
        raise "a pair with more or less than one =: #{pair.inspect}" if value.nil? || !extra.empty?
        [key, value].map do |part|
          part.gsub(ESCAPE) do
            byte = $~[:hex].hex
            raise "an unreserved byte was escaped: %#{$~[:hex]}" if byte.chr.match?(/[A-Za-z0-9\-._~]/)
            byte.chr
          end.b
        end
      end
    end

    it "comes out legal, decodes back to its pairs, and agrees with Rack and curl" do
      rng = Random.new(SEED)
      ITERATIONS.times do |i|
        form = Array.new(rng.rand(0..4)) { [random_key(rng), random_form(rng, 1)] }.to_h
        encoded = encode(form)
        context = "seed #{SEED}, iteration #{i}: #{form.inspect}"

        expect(encoded).to match(LEGAL), context
        expect(encoded.encoding).to eq(Encoding::US_ASCII), context
        pairs = expected_pairs(form)
        expect(decode(encoded)).to eq(pairs), context

        pairs.each do |key, value|
          expect(encoded).to include("#{Patron::Session.escape(key)}=#{Patron::Session.escape(value)}"), context
        end

        # Rack can not concatenate the keys of some of these, and Patron can
        begin
          rack = Rack::Utils.build_nested_query(form)
        rescue Encoding::CompatibilityError, ArgumentError
          next
        end
        # Rack leaves an empty pair for an empty Array inside an Array ("&k%5B%5D=x" for `[[], "x"]`),
        # which parsers skip and Patron does not send
        rack_pairs = rack.split("&").reject(&:empty?).map { |pair| pair.include?("=") ? pair : "#{pair}=" }.join("&")
        # and it drops a nil under an empty key altogether, where Patron sends "="
        ours, theirs = [encoded, rack_pairs.gsub("+", "%20").gsub("*", "%2A").gsub("%7E", "~")].map do |query|
          decode(query) - [["".b, "".b]]
        end
        expect(ours).to eq(theirs), context
      end
    end
  end
end
