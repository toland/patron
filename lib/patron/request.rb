# typed: true
# frozen_string_literal: true

require 'ipaddr'
require 'patron/util'
require 'patron/tls_checks'

module Patron

  # Represents the information necessary for an HTTP request. A data object with
  # validation in the setters, built by Session#build_request or by hand. A Request
  # can be reused: the extension reads its attributes once when the request starts,
  # so changing the URL and sending it again is fine.
  class Request
    ATTRIBUTES = %i[
      action url headers timeout connect_timeout dns_cache_timeout max_redirects
      username password auth_type proxy proxy_type no_proxy insecure cert_bundle_path
      ssl_version http_version ssl_cert ssl_cert_type ssl_key ssl_key_password
      ignore_content_length buffer_size download_byte_limit progress_callback
      automatic_content_encoding force_ipv4 low_speed_time low_speed_limit
      upload_data file_name multipart read_timeout cert_directory_path verify_hostname client_cert client_key
      cert_bundle cert_store ciphers cancellation connect_to
    ].freeze

    # The two ways to name the CAs to trust, see Session#cert_store
    LIBCURL_CA_ATTRIBUTES = %i[cert_bundle_path cert_directory_path cert_bundle].freeze

    # Any HTTP token works as a verb; the ones libcurl does not know natively are sent as custom requests
    ACTION_RE = /\A[A-Za-z][A-Za-z0-9-]*\z/

    CONNECT_TO_HOST_RE = /\A(?:\[[\h:.]+\]|[^\s:\[\]\/@\0]+):\d{1,5}\z/
    private_constant :CONNECT_TO_HOST_RE

    # Attributes without validation of their own

    # @return [String, nil]
    attr_accessor :url, :username, :password, :file_name, :proxy, :no_proxy, :ssl_version, :http_version,
                  :ssl_key_password

    # @return [Integer, nil]
    attr_accessor :proxy_type, :dns_cache_timeout, :download_byte_limit, :low_speed_time, :low_speed_limit

    # @return [Boolean, nil]
    attr_accessor :insecure, :ignore_content_length, :multipart, :automatic_content_encoding, :force_ipv4,
                  :verify_hostname

    # @return [String, Pathname, nil] the PEM text, or a path to it
    attr_accessor :ssl_cert, :ssl_key

    # @return [String, Symbol, nil]
    attr_accessor :ssl_cert_type

    # @return [#call, nil] called with `(dltotal, dlnow, ultotal, ulnow)`
    attr_accessor :progress_callback

    attr_reader :action

    attr_reader :headers

    attr_reader :timeout
    attr_reader :connect_timeout
    attr_reader :read_timeout

    attr_reader :max_redirects
    attr_reader :auth_type

    attr_reader :buffer_size

    attr_reader :upload_data

    attr_reader :cert_bundle_path
    attr_reader :cert_directory_path

    attr_reader :cert_bundle
    attr_reader :client_cert
    attr_reader :client_key
    attr_reader :ciphers

    attr_reader :cert_store

    # @return [#canceled?, #call, nil] see #cancellation=
    attr_reader :cancellation

    # @return [Hash{String => String}, nil] see Session#connect_to
    attr_reader :connect_to

    # Defaults to a GET with no timeouts and unlimited redirects. Attributes may be given as
    # keywords; `action` and `multipart` are applied first since `upload_data=` depends on them.
    #
    # @param attributes [Hash] attribute values by name
    def initialize(**attributes)
      attributes = Compat.rename_options(attributes)
      @action = :get
      @headers = {}
      @timeout = 0.0
      @connect_timeout = 0.0
      @max_redirects = -1
      @auth_type = Request::AuthBasic
      @force_ipv4 = false

      unknown = attributes.keys - ATTRIBUTES
      raise ArgumentError, "Unknown Request attributes: #{unknown.join(', ')}" unless unknown.empty?
      Request.check_one_way_to_trust_cas(attributes)

      %i[action multipart].each { |first| public_send("#{first}=", attributes[first]) if attributes.key?(first) }
      attributes.each { |name, value| public_send("#{name}=", value) unless %i[action multipart].include?(name) }
    end

    # The TLS attributes are checked as they are assigned, as on Session: see Session#cert_bundle_path=,
    # Session#cert_directory_path=, Session#cert_bundle=, Session#cert_store=, Session#client_cert= and
    # Session#client_key= for what each takes and what raises. As on Session, the CA file, directory and
    # blob on one side and the store on the other exclude each other: assigning one clears the other,
    # and giving both to Request.new raises ArgumentError

    # @param path [String, Pathname, nil] the path to a PEM file of CA certificates (`CURLOPT_CAINFO`)
    def cert_bundle_path=(path)
      @cert_bundle_path = trusted_ca_source(TLSChecks.ca_path(:cert_bundle_path, path))
    end

    # @param path [String, Pathname, nil] the path to a directory of hashed CA certificates (`CURLOPT_CAPATH`)
    def cert_directory_path=(path)
      @cert_directory_path = trusted_ca_source(TLSChecks.ca_path(:cert_directory_path, path))
    end

    # @param pem [String, nil] the PEM text of one or more CA certificates (`CURLOPT_CAINFO_BLOB`)
    def cert_bundle=(pem)
      @cert_bundle = trusted_ca_source(TLSChecks.cert_bundle(pem))
    end

    # @param store [OpenSSL::X509::Store, nil] the store to verify every connection of the request with
    # @raise [TypeError] for anything but a store
    def cert_store=(store)
      TLSChecks.cert_store(store)
      @cert_bundle_path = @cert_directory_path = @cert_bundle = nil unless store.nil?
      @cert_store = store
    end

    # @param certificate [String, nil] PEM text, or PKCS#12 bytes with #ssl_cert_type "P12" (`CURLOPT_SSLCERT_BLOB`)
    def client_cert=(certificate)
      @client_cert = TLSChecks.client_credential(:client_cert, certificate)
    end

    # @param key [String, nil] the PEM text of the private key (`CURLOPT_SSLKEY_BLOB`)
    def client_key=(key)
      @client_key = TLSChecks.client_credential(:client_key, key)
    end

    # @api private
    # @raise [ArgumentError] when the attributes name the CAs to trust both ways
    def self.check_one_way_to_trust_cas(attributes)
      given = LIBCURL_CA_ATTRIBUTES.select { |name| attributes[name] }
      return if given.empty? || attributes[:cert_store].nil?

      raise ArgumentError, "Give either cert_store or #{given.join(' and ')}, not both: they are two ways to say which CAs to trust"
    end

    # Set the type of authentication to use for this request.
    #
    # @param type [String, Symbol, Integer] `:basic`, `:digest`, `:any`, or a `Request::Auth*` constant
    def auth_type=(type)
      @auth_type = case type
      in :basic | "basic" | nil then Request::AuthBasic
      in :digest | "digest" then Request::AuthDigest
      in :any | "any" then Request::AuthAny
      in Integer then type
      else raise ArgumentError, "#{type.inspect} is an unknown authentication type"
      end
    end

    # Sets the request body. A Hash is form-encoded, unless the request is multipart, in which
    # case libcurl composes the body from it. An object that responds to `to_path` (a File, a
    # Tempfile) is uploaded from the file it names. An object that responds to `readpartial` or
    # `read` (a StringIO, an `IO.pipe` reader, a `Zlib::GzipReader`) is streamed: libcurl calls
    # `readpartial(length, buffer)` until it raises EOFError, or, when the object has no
    # `readpartial`, `read(length, buffer)` until it returns nil. `readpartial` sends whatever a
    # pipe or a socket has so far, where `read` waits for the full length. The body length comes
    # from `size` when it has one, then from a `Content-Length` header, and otherwise the body is
    # sent with chunked transfer-encoding. When the body has to be sent again (a 307/308 redirect,
    # say) the object is rewound with `seek` or `rewind`; one that cannot be rewound fails the
    # request with a Patron::Error. Anything else is sent as its `to_s`.
    #
    # @param data [Hash, #to_path, #read, #to_s, nil]
    def upload_data=(data)
      @upload_data = if Hash === data && !multipart
        Util.form_encode(data)
      else
        data
      end
    end

    # Sets the HTTP verb. Any HTTP token is accepted and sent as it is named, in upper case: GET,
    # HEAD, POST, PUT, PATCH, DELETE, OPTIONS, TRACE, QUERY, and the WebDAV ones (PROPFIND,
    # MKCOL, COPY, MOVE, LOCK...) alike. Every verb can carry a body except HEAD and TRACE, which
    # raise an ArgumentError when given one. POST, PUT and PATCH require a body.
    #
    # @param action [Symbol, String]
    def action=(action)
      name = action.to_s
      raise ArgumentError, "#{action.inspect} is not a valid HTTP verb" unless name.match?(ACTION_RE)
      @action = name.downcase.to_sym
    end

    # @param seconds [Numeric, nil] transfer timeout, fractional seconds allowed, 0 or nil to disable
    def timeout=(seconds)
      @timeout = validate_timeout(seconds)
    end

    # @param seconds [Numeric, nil] connect timeout, fractional seconds allowed, 0 or nil to disable
    def connect_timeout=(seconds)
      @connect_timeout = validate_timeout(seconds)
    end

    # Sets how long to wait for the next piece of the response, counted from the previous one
    # (or from when the connection is up), as opposed to #timeout which bounds the whole transfer.
    # Connecting, a redirect's next hop included, is left to #connect_timeout.
    # Exceeding it raises Patron::TimeoutError.
    #
    # @param seconds [#to_f, nil] fractional seconds allowed, nil for no limit
    # @raise [ArgumentError] when zero or negative
    def read_timeout=(seconds)
      return @read_timeout = nil if seconds.nil?
      raise ArgumentError, "Read timeout must be nil or a positive number of seconds" unless seconds.respond_to?(:to_f) && seconds.to_f > 0
      @read_timeout = seconds.to_f
    end

    # Sets what may cancel this request. It is asked whether it is canceled before anything is sent, and then
    # at least every 16 ms until the transfer is over (a stream included), from the thread performing the
    # request. Once it answers true the transfer is dropped and Patron::Aborted is raised. One that fires
    # after the request is over does nothing to it, and the Session forgets it then, unless it is the
    # Session's own #cancellation. Session#interrupt is unaffected and works with or without one.
    #
    # Anything with a `canceled?` will do, a Concurrent::Cancellation for one, and so will a callable
    #
    # @example
    #   canceled = false
    #   Thread.new { sleep 1; canceled = true }
    #   session.request(:get, "/slow", {}, cancellation: -> { canceled })
    #
    # @param cancellation [#canceled?, #call, nil]
    # @raise [ArgumentError] when it responds to neither
    def cancellation=(cancellation)
      @cancellation = Request.check_cancellation(cancellation)
    end

    # @api private
    # @param cancellation [Object]
    # @return [#canceled?, #call, nil] the cancellation
    # @raise [ArgumentError] when it responds to neither
    def self.check_cancellation(cancellation)
      unless cancellation.nil? || cancellation.respond_to?(:canceled?) || cancellation.respond_to?(:call)
        raise ArgumentError, "A cancellation must respond to #canceled? or #call, got #{cancellation.inspect}"
      end
      cancellation
    end

    # @param addresses [Hash{String => String}, nil] "host:port" => IP address, see Session#connect_to
    # @raise [ArgumentError] when a key has no port, or a value is not an IP address
    def connect_to=(addresses)
      @connect_to = Request.check_connect_to(addresses)
    end

    # @api private
    # @param addresses [Object]
    # @return [Hash{String => String}, nil] a frozen copy
    # @raise [ArgumentError] when a key has no port, or a value is not an IP address
    def self.check_connect_to(addresses)
      return if addresses.nil?
      raise ArgumentError, "connect_to must be a Hash of \"host:port\" => IP address" unless addresses.is_a?(Hash)

      # libcurl skips an entry it has no use for and does a lookup instead, so be strict here
      addresses.to_h do |host_and_port, address|
        unless host_and_port.to_s.match?(CONNECT_TO_HOST_RE)
          raise ArgumentError, "connect_to needs \"host:port\", got #{host_and_port.inspect}"
        end
        [host_and_port.to_s.dup.freeze, Request.ip_address(address).freeze]
      end.freeze
    end

    # @api private
    # @param address [Object]
    # @return [String] the address as libcurl takes it
    # @raise [ArgumentError] when it is not the IP address of one host
    def self.ip_address(address)
      raise ArgumentError if address.to_s.match?(%r{[/%\s]}) # IPAddr also takes networks and zones
      ip = IPAddr.new(address.to_s)
      ip.ipv6? ? "[#{ip}]" : ip.to_s
    rescue ArgumentError
      raise ArgumentError, "connect_to needs an IP address to connect to, got #{address.inspect}"
    end

    # @return [Array<String>, nil] #connect_to the way CURLOPT_CONNECT_TO wants it
    def connect_to_entries
      connect_to&.flat_map do |host_and_port, address|
        host, _, port = host_and_port.rpartition(":")
        # "example.com." is the same host, but whether libcurl thinks so depends on its version
        hosts = host.start_with?("[") ? [host] : [host.delete_suffix("."), "#{host.delete_suffix(".")}."]
        hosts.map { |name| "#{name}:#{port}:#{address}:" }
      end
    end

    # @param count [Integer] -1 for unlimited, 0 to not follow redirects
    def max_redirects=(count)
      raise ArgumentError, "Max redirects must be a positive integer, 0 or -1" if count.to_i < -1
      @max_redirects = count.to_i
    end

    # Sets the headers to send. Names that differ only in case are one header, so the last of them
    # wins, under its own spelling - that is how a request header replaces a Session one. A CR, LF or
    # NUL in a name or a value raises an ArgumentError, since libcurl would send what follows a line
    # break as a header of its own.
    #
    # @param new_headers [Hash] header name => value, both turned into Strings with `to_s`
    def headers=(new_headers)
      raise ArgumentError, "Headers must be a hash" unless new_headers.is_a?(Hash)
      spellings = {}
      @headers = new_headers.each_with_object({}) do |(name, value), headers|
        if name.to_s.match?(/[\r\n\0]/) || value.to_s.match?(/[\r\n\0]/)
          raise ArgumentError, "The #{name.to_s.inspect} header has a CR, LF or NUL in it"
        end
        folded = name.to_s.downcase
        headers.delete(spellings[folded]) if spellings.key?(folded)
        spellings[folded] = name
        headers[name] = value
      end
    end

    # @param list [String, Array<String>, nil] the TLS cipher suites to allow, see Session#ciphers. An Array
    #   is joined with colons, as OpenSSL::SSL::SSLContext#ciphers= does
    def ciphers=(list)
      list = list.join(":") if list.is_a?(Array)
      raise TypeError, "ciphers takes a String or an Array of Strings, not #{list.class}" unless list.nil? || list.is_a?(String)
      @ciphers = list
    end

    # @param size [Integer, nil] the receive buffer size libcurl should use, nil for its default
    def buffer_size=(size)
      raise ArgumentError, "Buffer size must be a positive integer greater than 0 or nil" if !size.nil? && size.to_i < 1
      @buffer_size = size&.to_i
    end

    # @return [String, nil] the "user:password" pair for HTTP authentication, or nil when either is missing
    def credentials
      return nil if username.nil? || password.nil?
      "#{username}:#{password}"
    end

    # @return [String] the HTTP verb in upper case
    def action_name = action.to_s.upcase

    # @return [Hash{Symbol => Object}] every attribute by name
    def to_h = ATTRIBUTES.to_h { |name| [name, public_send(name)] }

    # Secrets are left out, so that a Request in a log or an exception message does not give them away
    SECRET_ATTRIBUTES = %i[password ssl_key_password client_key].freeze
    # Headers whose values are credentials
    SECRET_HEADERS = %w[authorization proxy-authorization cookie].freeze
    # Attributes holding a URL that may carry a user name and password
    URL_ATTRIBUTES = %i[url base_url proxy].freeze
    REDACTED = '[REDACTED]'
    private_constant :SECRET_HEADERS, :URL_ATTRIBUTES, :REDACTED

    # @return [String] the attributes that are set, with the secrets among them redacted
    def inspect
      shown = to_h.filter_map do |name, value|
        next if value.nil?
        "#{name}=#{Request.inspect_attribute(name, value)}"
      end
      "#<#{self.class} #{shown.join(' ')}>"
    end

    # @api private
    # @return [String] the value as #inspect shows it, the secrets in it redacted: secret attributes as
    #   a whole, credential headers, and the password in a URL (or the user, when there is no password)
    def self.inspect_attribute(name, value)
      if SECRET_ATTRIBUTES.include?(name)
        REDACTED
      elsif name == :headers && value.is_a?(Hash)
        value.to_h { |header, v| [header, SECRET_HEADERS.include?(header.to_s.downcase) ? REDACTED : v] }.inspect
      elsif URL_ATTRIBUTES.include?(name) && value.is_a?(String)
        value.sub(%r{\A((?:[a-z][a-z0-9+.-]*:)?//|(?![a-z][a-z0-9+.-]*://))([^/?#@\s]*)@}i) do
          prefix, userinfo = $1, $2.to_s
          user, password = userinfo.split(":", 2)
          password ? "#{prefix}#{user}:#{REDACTED}@" : "#{prefix}#{REDACTED}@"
        end.inspect
      else
        value.inspect
      end
    end

    # @return [Boolean] whether the other request is configured identically
    def eql?(other)
      Request === other && to_h == other.to_h
    end
    alias == eql?

    def hash = to_h.hash

    # @return [Hash] every attribute, so that Marshal round-trips are complete
    def marshal_dump = to_h

    # @param attributes [Hash]
    def marshal_load(attributes)
      initialize(**attributes.compact.except(:progress_callback))
      @progress_callback = attributes[:progress_callback]
    end

    private

    def trusted_ca_source(value)
      @cert_store = nil unless value.nil?
      value
    end

    def validate_timeout(seconds)
      return nil if seconds.nil?
      raise ArgumentError, "Timeout must be a positive number" if seconds.to_f < 0
      seconds.to_f
    end
  end
end
