# typed: true
# frozen_string_literal: true

module Patron
  # Contains methods used for decoding the HTTP response body. These are only ever used internally
  # by the Response class.
  # @rbs module-self ResponseHead
  module ResponseDecoding

    # @rbs @body: String?

    private

    MISREPORTED_ENCODING_ERROR = <<~EOF
      The server stated that the response has the charset matching %{declared}, but the actual
      response body failed to decode as such (not flagged as `valid_encoding?')
      Maybe the response body has a different encoding than suggested by the
      server, or a binary response has been tagged by the server as text by mistake.
      If you are performing requests against servers that are known to report wrong or invalid charsets, use
      `Response#body' instead and handle the character set coercion externally. For instance, you may elect to parse
      the resulting HTML/XML for charset declarations.
    EOF

    INVALID_CHARSET_NAME_ERROR = <<~EOF
      The server specified an invalid charset in the Content-Type header (%{content_type}), \
      or Ruby does not support this charset. If you are performing requests against servers \
      that are known to report wrong or invalid charsets, use 'Response#body` instead \
      and handle the character set coercion at call site.
    EOF

    INTERNAL_CHARSET_MISMATCH_ERROR = <<~EOF
      The response body is %{source_encoding}, but the current \
      `Encoding.default_internal' (or the encoding for a new empty string if you never \
      set `Encoding.default_internal') - %{target_encoding} - cannot be used to represent the response body in \
      a lossless way. Your options are:
      a) using `Response#body' instead
      b) switching your Ruby process to an encoding that supports the needed repertoire
      c) using `Response#inspectable_body' to convert the body in a lossy way
    EOF

    #: (bool strict) -> String
    def decode_body(strict)
      body_encoding = encoding_from_headers_or_binary

      # Re-tag a copy, so that #body stays binary no matter what the server claimed
      tagged = @body.to_s.dup.force_encoding(body_encoding)
      unless tagged.valid_encoding?
        raise HeaderCharsetInvalid, MISREPORTED_ENCODING_ERROR % { declared: body_encoding }
      end

      if strict
        convert_encoding_and_raise(tagged)
      else
        tagged.encode(internal_encoding, undef: :replace, replace: '?')
      end
    end

    #: (String str) -> String
    def convert_encoding_and_raise(str)
      internal = internal_encoding
      str.encode(internal)
    rescue Encoding::UndefinedConversionError
      enc = str.encoding == Encoding::BINARY ? 'binary' : str.encoding.to_s
      raise NonRepresentableBody,
        INTERNAL_CHARSET_MISMATCH_ERROR % { source_encoding: enc, target_encoding: internal }
    end

    #: -> Encoding
    def encoding_from_headers_or_binary
      return Encoding::BINARY unless (charset_name = charset_from_content_type)
      # "internal" finds nil while Encoding.default_internal is unset
      Encoding.find(charset_name) || raise(ArgumentError, "#{charset_name} names no encoding")
    rescue ArgumentError # invalid charset name
      raise HeaderCharsetInvalid,
            INVALID_CHARSET_NAME_ERROR % { content_type: content_type_header.inspect }
    end

    #: -> Encoding
    def internal_encoding
      # `Encoding.default_internal` is nil on a stock Ruby while a new empty String is UTF-8,
      # so the String is the better oracle for "what does this process speak"
      Encoding.default_internal || ''.encoding
    end
  end

  private_constant :ResponseDecoding
end
