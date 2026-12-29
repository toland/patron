# typed: strict
# frozen_string_literal: true

# What rbi/generated/patron.rbi can not say, as YARD can not: the methods and constants of
# ext/patron/session_ext.c, the overloads, and the Data members. See sig/patron/ for the
# same for RBS

module Patron
  sig { returns(String) }
  def self.libcurl_version; end

  sig { returns([Integer, Integer, Integer]) }
  def self.libcurl_version_exact; end

  sig { returns(T::Hash[Symbol, T.untyped]) }
  def self.libcurl_features; end

  module Util
    include ::Kernel

    sig { params(pairs: T::Array[[String, String]]).returns(String) }
    def self.encode_form_pairs(pairs); end
  end

  module ProxyType
    HTTP = T.let(T.unsafe(nil), Integer)
    HTTP_1_0 = T.let(T.unsafe(nil), Integer)
    HTTPS = T.let(T.unsafe(nil), Integer)
    SOCKS4 = T.let(T.unsafe(nil), Integer)
    SOCKS5 = T.let(T.unsafe(nil), Integer)
    SOCKS4A = T.let(T.unsafe(nil), Integer)
    SOCKS5_HOSTNAME = T.let(T.unsafe(nil), Integer)
  end

  class Request
    AuthBasic = T.let(T.unsafe(nil), Integer)
    AuthDigest = T.let(T.unsafe(nil), Integer)
    AuthAny = T.let(T.unsafe(nil), Integer)
    SSL_VERSIONS = T.let(T.unsafe(nil), T::Hash[String, Integer])
    HTTP_VERSIONS = T.let(T.unsafe(nil), T::Hash[String, Integer])

    # Deprecated, see #cert_bundle_path
    sig { returns(T.nilable(T.any(String, Pathname))) }
    def cacert; end

    sig { params(path: T.nilable(T.any(String, Pathname))).void }
    def cacert=(path); end
  end

  class Session
    sig { params(value: String).returns(String) }
    def self.escape(value); end

    sig { params(value: String).returns(String) }
    def self.unescape(value); end

    sig { params(value: String).returns(String) }
    def escape(value); end

    sig { params(value: String).returns(String) }
    def unescape(value); end

    sig { params(value: String).returns(String) }
    def urlencode(value); end

    sig { params(value: String).returns(String) }
    def urldecode(value); end

    sig { returns(T.self_type) }
    def interrupt; end

    # Deprecated, see #cert_bundle_path
    sig { returns(T.nilable(T.any(String, Pathname))) }
    def cacert; end

    sig { params(path: T.nilable(T.any(String, Pathname))).void }
    def cacert=(path); end

    private

    sig { params(request: Patron::Request).returns(Patron::Response) }
    def handle_request(request); end

    sig { params(request: Patron::Request).returns(T::Array[String]) }
    def handle_peer_certificates(request); end

    sig { params(request: Patron::Request).returns([Integer, String, Integer, String]) }
    def transfer_start(request); end

    sig { params(maxlen: T.nilable(Integer), buf: String, kept: Integer).returns(T.nilable(Integer)) }
    def transfer_read(maxlen, buf, kept = 0); end

    sig { returns(T.nilable([Integer, Integer, T::Hash[Symbol, Float], T::Boolean, String])) }
    def transfer_finish; end

    sig { returns(T::Boolean) }
    def busy?; end

    sig { params(path: String).void }
    def set_cookie_file(path); end

    sig { params(io: T.untyped).void }
    def set_debug_io(io); end
  end

  class ResponseStream
    # Sorbet does not check a method of lib/ against overloads, so these are the two in one
    sig { params(blk: T.nilable(T.proc.params(chunk: String).void)).returns(T.any(T.self_type, T::Enumerator[String])) }
    def each(&blk); end

    sig { params(blk: T.nilable(T.proc.params(line: String).void)).returns(T.any(T.self_type, T::Enumerator[String])) }
    def each_line(&blk); end
  end

  module HeaderParser
    class SingleResponseHeaders < Data
      sig { returns(String) }
      def status_line; end

      sig { returns(T::Array[String]) }
      def headers; end
    end
  end

  class SSEClient
    class Event < Data
      sig { returns(String) }
      def type; end

      sig { returns(String) }
      def data; end

      sig { returns(T.nilable(String)) }
      def id; end
    end
  end

  # Modules whose methods call Kernel ones (raise, Integer) or, for ResponseDecoding, the
  # ResponseHead ones of the class they are mixed into
  module TLSChecks
    include ::Kernel
  end

  module ResponseHead
    include ::Kernel
  end

  module ResponseDecoding
    include ::Kernel
    include ::Patron::ResponseHead
  end

  module Compat
    module ResponseArguments
      include ::Kernel
    end
  end
end
