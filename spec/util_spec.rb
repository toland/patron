# frozen_string_literal: true


describe Patron::Util, :unit do

  describe :form_encode do
    def encode(hash) = Patron::Util.form_encode(hash)

    it "nests Hashes and Arrays the way Rack does" do
      expect(encode(a: { b: 1, c: { d: "x" } })).to eq("a%5Bb%5D=1&a%5Bc%5D%5Bd%5D=x")
      expect(encode(ids: [1, 2])).to eq("ids%5B%5D=1&ids%5B%5D=2")
      expect(encode(a: [{ b: 1 }, { b: 2 }])).to eq("a%5B%5D%5Bb%5D=1&a%5B%5D%5Bb%5D=2")
      expect(encode(a: [], b: {}, c: 1)).to eq("c=1")
    end

    it "parses back with Rack's rules, with nil as an empty value" do
      encoded = encode("a b" => { "c&d" => "e=f+g" }, ids: [1, "x y"], k: nil, n: true)
      expect(encoded).to eq("a%20b%5Bc%26d%5D=e%3Df%2Bg&ids%5B%5D=1&ids%5B%5D=x%20y&k=&n=true")
    end

    it "escapes every byte the way Session.escape does" do
      bytes = (0..255).map(&:chr).join.b
      expect(encode(bytes => bytes)).to eq("#{Patron::Session.escape(bytes)}=#{Patron::Session.escape(bytes)}")
      expect(encode("é" => "ü")).to eq("%C3%A9=%C3%BC")
    end

    it "encodes a value too large for curl_easy_escape" do
      # libcurl refuses to escape into more than 24MB, which 10MB of binary needs
      value = Random.new(42).bytes(10 * 1024 * 1024)
      encoded = encode(blob: value)
      expect(Patron::Session.unescape(encoded.delete_prefix("blob="))).to eq(value)
    end

    it "gives an empty String for an empty Hash" do
      expect(encode({})).to eq("")
    end

    it "refuses anything but a Hash" do
      expect { encode([["a", "b"]]) }.to raise_error(ArgumentError, /Only a Hash/)
    end

    it "refuses pairs that are not two Strings" do
      expect { Patron::Util.encode_form_pairs([["a", 1]]) }.to raise_error(TypeError)
      expect { Patron::Util.encode_form_pairs([["a"]]) }.to raise_error(ArgumentError)
    end
  end

  describe :build_query_pairs_from_hash do
    
    it "correctly serializes a simple hash" do
      hash = {:foo => "bar", "baz" => 42}
      array = Patron::Util.build_query_pairs_from_hash(hash)
      expect(array.size).to be == 2
      expect(array).to include("foo=bar")
      expect(array).to include("baz=42")
    end
    
    it "correctly serializes a more complex hash" do
      hash = {
        :foo => "bar",
        :baz => {
          "quux" => {
            :zing => {
              :ying => 42
            }
          },
          :blargh => {
            :spaz => "sox",
            :razz => "matazz"
          }
        }
      }
      array = Patron::Util.build_query_pairs_from_hash(hash)
      expect(array.size).to be == 4
      expect(array).to include("foo=bar")
      expect(array).to include("baz[quux][zing][ying]=42")
      expect(array).to include("baz[blargh][spaz]=sox")
      expect(array).to include("baz[blargh][razz]=matazz")
    end
  end

  describe :build_query_string_from_hash do
    it "correctly serializes a simple hash" do
      hash = {:foo => "bar", "baz" => 42}
      array = Patron::Util.build_query_string_from_hash(hash).split('&')
      expect(array.size).to be == 2
      expect(array).to include("foo=bar")
      expect(array).to include("baz=42")
    end
    it "correctly serializes a more complex hash" do
      hash = {
        :foo => "bar",
        :baz => {
          "quux" => {
            :zing => {
              :ying => 42
            }
          },
          :blargh => {
            :spaz => "sox",
            :razz => "matazz"
          }
        }
      }
      array = Patron::Util.build_query_string_from_hash(hash).split('&')
      expect(array.size).to be == 4
      expect(array).to include("foo=bar")
      expect(array).to include("baz[quux][zing][ying]=42")
      expect(array).to include("baz[blargh][spaz]=sox")
      expect(array).to include("baz[blargh][razz]=matazz")
    end
  end

end
