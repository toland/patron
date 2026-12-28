# typed: true
# frozen_string_literal: true

module Patron
  module Util
    module_function

    # Encodes a Hash as a query string or an `application/x-www-form-urlencoded` body. It nests the
    # way Rack does - `{a: {b: 1}}` is "a%5Bb%5D=1" and `{ids: [1, 2]}` is "ids%5B%5D=1&ids%5B%5D=2" -
    # except that `nil` is sent as an empty value ("k="), as Patron always did, and not as a bare
    # key. Keys and values are escaped like {Session.escape} does it.
    #
    # @return [String]
    #: (Hash[untyped, untyped] hash) -> String
    def form_encode(hash)
      raise ArgumentError, "Only a Hash can be form-encoded, not #{hash.class}" unless hash.is_a?(Hash)
      Util.encode_form_pairs(form_pairs(hash, nil, [], []))
    end

    # The `[key, value]` String pairs of a nested Hash or Array, Rack style. The values that are
    # Strings already are not copied. `enclosing` holds the Hashes and Arrays `value` is inside of, so
    # that one which contains itself raises rather than recursing until the stack runs out
    #
    # @api private
    #: (untyped value, String? prefix, Array[[String, String]] pairs, Array[untyped] enclosing) -> Array[[String, String]]
    def form_pairs(value, prefix, pairs, enclosing)
      case value
      when Hash, Array
        raise ArgumentError, "The form contains itself at #{prefix}" if enclosing.any? { |outer| outer.equal?(value) }
        enclosing.push(value)
        if value.is_a?(Hash)
          # A nested key is built from bytes, which is all that gets encoded: keys in, say, UTF-8 and
          # Shift_JIS could not be concatenated as they are
          value.each_pair { |k, v| form_pairs(v, prefix ? "#{prefix.b}[#{k.to_s.b}]" : k.to_s, pairs, enclosing) }
        else
          value.each { |v| form_pairs(v, "#{prefix.to_s.b}[]", pairs, enclosing) }
        end
        enclosing.pop
      else
        pairs << [prefix.to_s, value.is_a?(String) ? value : value.to_s]
      end
      pairs
    end

    # Flattens a (possibly nested) Hash into "key[sub]=value" pairs, Rack style
    #
    # @deprecated Use {Util.form_encode}, which escapes the keys too and nests Arrays as well as Hashes
    #: (Hash[untyped, untyped] hash, ?bool escape_values, ?String? prefix, ?Array[String] pairs) -> Array[String]
    def build_query_pairs_from_hash(hash, escape_values = false, prefix = nil, pairs = [])
      hash.each_pair do |k, v|
        key = prefix ? "#{prefix}[#{k}]" : k.to_s
        if v.is_a?(Hash)
          build_query_pairs_from_hash(v, escape_values, key, pairs)
        else
          v = Patron::Session.escape(v.to_s) if escape_values
          pairs << "#{key}=#{v}"
        end
      end
      pairs
    end

    # @deprecated Use {Util.form_encode}, which escapes the keys too and nests Arrays as well as Hashes
    #: (Hash[untyped, untyped] hash, ?bool escape_values) -> String
    def build_query_string_from_hash(hash, escape_values = false)
      build_query_pairs_from_hash(hash, escape_values).join('&')
    end
  end
end
