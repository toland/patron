# typed: true
# frozen_string_literal: true

require 'uri'
require 'patron/error'
require 'patron/tls_checks'
require 'patron/request'
require 'patron/header_parser'
require 'patron/headers'
require 'patron/response_head'
require 'patron/response_decoding'
require 'patron/response'
require 'patron/response_stream'
require 'patron/transfer_stats'
require 'patron/session_ext'
require 'patron/util'
require 'patron/compat'

module Patron

  # This class represents multiple request/response transactions with an HTTP
  # server. This is the primary API for Patron.
  #
  # A Session owns a libcurl multi handle with its connection cache, so requests to the
  # same host reuse connections. A Session performs one request at a time: use one Session
  # per thread (or per fiber). Performing a request while another thread is already
  # performing one on the same Session raises Patron::Error. A Session belongs to the Ractor
  # that created it and cannot be sent to or shared with another one; Requests and Responses can.
  class Session
    # @rbs @cookie_file_path: String?
    # @rbs @debug_io: untyped

    # @return [Numeric] HTTP connection timeout in seconds. Defaults to 1 second.
    #: (Integer | Float)?
    attr_accessor :connect_timeout

    # @return [Numeric] HTTP transaction timeout in seconds. Defaults to 5 seconds.
    #: (Integer | Float)?
    attr_accessor :timeout

    # @return [Integer] DNS cache timeout in seconds. Defaults to 60 seconds. Set to 0 for no cache, or to -1 for indefinite caching.
    #: Integer?
    attr_accessor :dns_cache_timeout

    # Maximum number of redirects to follow
    # Set to 0 to disable and -1 to follow all redirects. Defaults to 5.
    # @return [Integer]
    #: Integer?
    attr_accessor :max_redirects

    # @return [String] The URL to prepend to all requests.
    #: String?
    attr_accessor :base_url

    # Username for http authentication
    # @return [String,nil] the HTTP basic auth username
    #: String?
    attr_accessor :username

    # Password for http authentication
    # @return [String,nil] the HTTP basic auth password
    #: String?
    attr_accessor :password

    # @return [String] Proxy URL in cURL format ('hostname:8080')
    #: String?
    attr_accessor :proxy

    # @return [Integer] Proxy type (default is HTTP)
    # @see Patron::ProxyType
    #: Integer?
    attr_accessor :proxy_type

    # @return [String, nil] the hosts to reach without the proxy, comma-separated, in the NO_PROXY
    #   format libcurl understands ("example.com,.internal,10.0.0.0/8", or "*" for all of them). nil, the
    #   default, has libcurl read NO_PROXY or no_proxy from the environment, even for a proxy set here;
    #   an empty String uses the proxy for every host whatever the environment says
    #: String?
    attr_accessor :no_proxy

    # @return [Hash] headers used in all requests.
    #: Hash[untyped, untyped]
    attr_accessor :headers

    # @return [Symbol] the authentication type for the request (`:basic`, `:digest` or `:any`).
    # @see Patron::Request#auth_type
    #: (Symbol | String | Integer)?
    attr_accessor :auth_type

    # @return [Boolean] `true` if SSL certificate verification is disabled.
    # Please consider twice before using this option..
    #: bool?
    attr_accessor :insecure

    # @return [String] the SSL version for the requests, or nil if all versions are permitted.
    # The supported values are the keys of Patron::Request::SSL_VERSIONS:
    # "TLSv1", "TLSv1_0", "TLSv1_1", "TLSv1_2" and "TLSv1_3".
    #: String?
    attr_accessor :ssl_version

    # @return [String, Array<String>, nil] the TLS cipher suites to allow, in the format libcurl's TLS
    #   backend takes - for OpenSSL a cipher string like "ECDHE+AESGCM:!aNULL", as with
    #   OpenSSL::SSL::SSLContext#ciphers=. An Array is joined with colons. nil leaves the backend's
    #   defaults. With OpenSSL these are the TLS 1.2 and older suites; TLS 1.3 has suites of its own,
    #   which this does not change (libcurl's `CURLOPT_SSL_CIPHER_LIST`)
    #: (String | Array[String])?
    attr_accessor :ciphers

    # @return [String] the HTTP version for the requests, or "None" if libcurl is to choose permitted versions.
    # The supported values are the keys of Patron::Request::HTTP_VERSIONS: "None", "HTTPv1_0", "HTTPv1_1",
    # "HTTPv2_0", "HTTPv2_TLS", "HTTPv2_PRIOR", "HTTPv3" and (with libcurl 7.88+) "HTTPv3_ONLY".
    #: String?
    attr_accessor :http_version

    # @!group Trusted CAs
    #
    # There are two ways to say which CAs to trust, and they exclude each other: what libcurl takes
    # natively (#cert_bundle_path, #cert_directory_path, #cert_bundle - use these when you can), or an
    # OpenSSL::X509::Store (#cert_store). Assigning one way clears the other, and giving both to
    # Session.new or to one request raises ArgumentError; a request that names its CAs one way replaces
    # whatever the Session has, either way, and `nil` given to a request counts as not given. With none
    # of them, libcurl uses the CAs it was built with; any of the first three replaces those rather
    # than adding to them. Each writer checks what it is given and raises on the spot, rather than
    # from the first request, when it is plainly meant for one of the others.

    # The path to a file of CA certificates in PEM, one after the other, such as the bundle your OS
    # ships or one with your private CA in it. Was `cacert` in Patron 1.1, which still works and warns.
    #
    #   session.cert_bundle_path = "/etc/ssl/private-ca.pem"
    #
    # libcurl's `CURLOPT_CAINFO`. Goes together with #cert_directory_path; clears #cert_store. For the
    # PEM text itself use #cert_bundle, for an OpenSSL::X509::Store #cert_store. Replaces the CA bundle
    # and directory libcurl was built with - except with the libcurl macOS ships, which falls back to
    # the system's trust settings whatever it is given.
    #
    # @return [String, Pathname, nil] the path, or `nil` for the libcurl default
    #: (String | Pathname)?
    attr_reader :cert_bundle_path

    # The path to a directory of CA certificates in PEM, each named by the hash of its subject (as
    # `openssl rehash` or `c_rehash` leave them). libcurl looks certificates up in it as it needs them.
    #
    #   session.cert_directory_path = "/etc/ssl/private-cas"
    #
    # libcurl's `CURLOPT_CAPATH`. Goes together with #cert_bundle_path; clears #cert_store. Not every
    # TLS backend supports it (OpenSSL does).
    #
    # @return [String, Pathname, nil] the path, or `nil` for none
    #: (String | Pathname)?
    attr_reader :cert_directory_path

    # The CA certificates themselves, as the PEM text of one or more certificates one after the
    # other - what a file for #cert_bundle_path would hold. libcurl copies them, so nothing has to be
    # written to disk. PEM only: libcurl does not take DER here, convert a DER certificate with
    # `OpenSSL::X509::Certificate.new(der).to_pem`.
    #
    #   session.cert_bundle = ENV.fetch("PRIVATE_CA_PEM") # "-----BEGIN CERTIFICATE-----\nMIID..."
    #   session.cert_bundle = [root_ca, intermediate_ca].map(&:to_pem).join
    #
    # libcurl's `CURLOPT_CAINFO_BLOB`, which needs a TLS backend that supports it, such as OpenSSL.
    # Clears #cert_store. For a path to the PEM file use #cert_bundle_path.
    #
    # @return [String, nil] the PEM text, or `nil` for none
    #: String?
    attr_reader :cert_bundle

    # An OpenSSL::X509::Store to verify servers with, for when the CAs are not to be had as files or
    # PEM text - a store with a verify_callback, CRLs or flags of its own, say.
    #
    #   session.cert_store = OpenSSL::X509::Store.new.tap(&:set_default_paths)
    #
    # libcurl can not take a store, so for a request with one it verifies nothing itself. Instead, each
    # time a connection is up and before the request goes out on it, the certificates the server
    # presented go to the store (as an OpenSSL::X509::StoreContext with the SSL server purpose, so its
    # flags, CRLs and verify_callback all apply), and the server's own certificate has to be issued for
    # the host name unless #verify_hostname is false. That happens for every connection, each hop of
    # a redirect included; a plain HTTP hop has nothing to verify. A store that refuses raises
    # Patron::CertificateVerificationError, and nothing of the request has been sent.
    #
    # What that costs: such a request never reuses a connection, its own or another request's, and
    # does not resume a TLS session either, so every request (and every redirect) makes a new
    # connection with a full handshake. And libcurl presents the client certificate, if there is one,
    # during that handshake - before the store has looked at the server. Prefer #cert_bundle_path or
    # #cert_directory_path when you have the CAs as files. Needs a TLS backend that reports the server's
    # certificates (OpenSSL, LibreSSL and GnuTLS do). Clears #cert_bundle_path, #cert_directory_path
    # and #cert_bundle.
    #
    # @return [OpenSSL::X509::Store, nil] the store, or `nil` for none
    #: OpenSSL::X509::Store?
    attr_reader :cert_store

    # @param path [String, Pathname, nil] the path to a PEM file of CA certificates. Clears #cert_store unless nil
    # @raise [ArgumentError] for PEM text, which goes to #cert_bundle=
    # @raise [TypeError] for an OpenSSL::X509::Store, which goes to #cert_store=
    #: ((String | Pathname)? path) -> void
    def cert_bundle_path=(path)
      @cert_bundle_path = trusted_ca_source(TLSChecks.ca_path(:cert_bundle_path, path))
    end

    # @param path [String, Pathname, nil] the path to a directory of hashed CA certificates. Clears
    #   #cert_store unless nil
    # @raise [ArgumentError] for PEM text, which goes to #cert_bundle=
    # @raise [TypeError] for an OpenSSL::X509::Store, which goes to #cert_store=
    #: ((String | Pathname)? path) -> void
    def cert_directory_path=(path)
      @cert_directory_path = trusted_ca_source(TLSChecks.ca_path(:cert_directory_path, path))
    end

    # @param pem [String, nil] the PEM text of one or more CA certificates. Clears #cert_store unless nil
    # @raise [ArgumentError] for a Pathname, or a String with no PEM certificate in it - a path (which goes to
    #   #cert_bundle_path= or #cert_directory_path=), DER or anything else
    # @raise [TypeError] for anything but a String or a Pathname, such as an OpenSSL::X509::Store
    #: (String? pem) -> void
    def cert_bundle=(pem)
      @cert_bundle = trusted_ca_source(TLSChecks.cert_bundle(pem))
    end

    # @param store [OpenSSL::X509::Store, nil] clears #cert_bundle_path, #cert_directory_path and #cert_bundle
    #   unless nil
    # @raise [TypeError] for anything but a store
    #: (OpenSSL::X509::Store? store) -> void
    def cert_store=(store)
      TLSChecks.cert_store(store)
      @cert_bundle_path = @cert_directory_path = @cert_bundle = nil unless store.nil?
      @cert_store = store
    end
    # @!endgroup

    # Whether the server certificate has to be issued for the host name in the URL. `false` accepts a
    # certificate for another name, while still checking that a trusted CA signed it - for a server
    # reached by IP address, say. #insecure turns off both checks.
    #
    #   session.verify_hostname = false
    #
    # libcurl's `CURLOPT_SSL_VERIFYHOST` (0 for `false`). With a #cert_store, which checks the name
    # itself, `false` has it skip that check the same way.
    #
    # @return [Boolean, nil] `nil` (the default) and `true` verify the name, `false` does not
    #: bool?
    attr_accessor :verify_hostname

    # @!group Client certificate
    #
    # A client certificate (mutual TLS) is given either as paths to files (#ssl_cert, #ssl_key) or as
    # the certificate and key themselves (#client_cert, #client_key). #ssl_cert_type says what form
    # the certificate is in either way, and #ssl_key_password unlocks an encrypted key.

    # The path to the client certificate file, in the form #ssl_cert_type names. A PKCS#12 file
    # holds the key too; a PEM certificate needs #ssl_key unless the key is in the same file.
    #
    #   session.ssl_cert = "/path/to/client.pem"
    #
    # libcurl's `CURLOPT_SSLCERT`. To give the certificate itself rather than a path, use #client_cert.
    #
    # @return [String, Pathname, nil] the path, or `nil` for no client certificate
    #: (String | Pathname)?
    attr_accessor :ssl_cert

    # The form the client certificate is in, whether given as #ssl_cert or #client_cert: "PEM" (the
    # libcurl default), "DER" or "P12" (PKCS#12, which holds the key as well).
    #
    #   session.ssl_cert_type = "P12"
    #
    # libcurl's `CURLOPT_SSLCERTTYPE`.
    #
    # @return [String, Symbol, nil] the type, or `nil` for PEM
    #: (String | Symbol)?
    attr_accessor :ssl_cert_type

    # The path to the PEM private key for the client certificate, when it is not in the certificate
    # file itself (as it is with PKCS#12).
    #
    #   session.ssl_key = "/path/to/client_key.pem"
    #
    # libcurl's `CURLOPT_SSLKEY`. To give the key itself rather than a path, use #client_key.
    #
    # @return [String, Pathname, nil] the path, or `nil`
    #: (String | Pathname)?
    attr_accessor :ssl_key

    # The password for an encrypted client key, wherever it is: #ssl_key, #client_key, or inside a
    # PKCS#12 #ssl_cert or #client_cert. Redacted from #inspect.
    #
    #   session.ssl_key_password = ENV.fetch("CLIENT_KEY_PASSWORD")
    #
    # libcurl's `CURLOPT_KEYPASSWD`.
    #
    # @return [String, nil] the password, or `nil` for an unencrypted key
    #: String?
    attr_accessor :ssl_key_password

    # The client certificate itself rather than a path to it: PEM text, or the bytes of a PKCS#12
    # bundle with #ssl_cert_type "P12". libcurl copies it, so nothing has to be written to disk.
    #
    #   session.client_cert = ENV.fetch("CLIENT_CERT_PEM") # "-----BEGIN CERTIFICATE-----\nMIID..."
    #   session.client_cert = File.binread("client.p12") # with ssl_cert_type = "P12"
    #
    # libcurl's `CURLOPT_SSLCERT_BLOB`, which needs a TLS backend that supports it, such as OpenSSL.
    # Takes the place of #ssl_cert; for a path use that.
    #
    # @return [String, nil] the certificate, or `nil`
    #: String?
    attr_reader :client_cert

    # The private key for the client certificate itself rather than a path to it, as PEM text, when
    # the key is not part of #client_cert already (as it is with PKCS#12). Redacted from #inspect.
    #
    #   session.client_key = ENV.fetch("CLIENT_KEY_PEM") # "-----BEGIN PRIVATE KEY-----\nMIIE..."
    #
    # libcurl's `CURLOPT_SSLKEY_BLOB`, which needs a TLS backend that supports it, such as OpenSSL.
    # Takes the place of #ssl_key; for a path use that.
    #
    # @return [String, nil] the key, or `nil`
    #: String?
    attr_reader :client_key

    # @param certificate [String, nil] PEM text, or PKCS#12 bytes with #ssl_cert_type "P12"
    # @raise [ArgumentError] for a Pathname, or a String naming an existing file: paths go to #ssl_cert=
    # @raise [TypeError] for anything else but a String
    #: (String? certificate) -> void
    def client_cert=(certificate)
      @client_cert = TLSChecks.client_credential(:client_cert, certificate)
    end

    # @param key [String, nil] PEM text
    # @raise [ArgumentError] for a Pathname, or a String naming an existing file: paths go to #ssl_key=
    # @raise [TypeError] for anything else but a String
    #: (String? key) -> void
    def client_key=(key)
      @client_key = TLSChecks.client_credential(:client_key, key)
    end
    # @!endgroup

    # @return [Boolean] whether Content-Range and Content-Length headers should be ignored
    #: bool?
    attr_accessor :ignore_content_length

    # @return [Integer, nil]
    # Set the buffer size for this request. This option will
    # only be set if buffer_size is non-nil
    #: Integer?
    attr_accessor :buffer_size

    # @return [String, nil]
    # Sets the name of the charset to assume for the response. The argument should be a String that
    # is an acceptable argument for `Encoding.find()` in Ruby. The variable will only be used if the
    # response does not specify a charset in it's `Content-Type` header already, if it does that charset
    # will take precedence.
    #: String?
    attr_accessor :default_response_charset

    # @return [Boolean] Force curl to use IPv4
    #: bool?
    attr_accessor :force_ipv4

    # @return [Boolean] Support automatic Content-Encoding decompression and set liberal Accept-Encoding headers
    #: bool?
    attr_accessor :automatic_content_encoding

    # @return [Integer, nil] the maximum number of bytes to download. If it is set to nil
    #    (default) no limit will be applied. Exceeding it raises Patron::DownloadLimitExceeded.
    #: Integer?
    attr_accessor :download_byte_limit

    # @return [Integer, nil] the time in number seconds that the transfer speed should be below the
    #     `low_speed_limit` for the library to consider it too slow and abort.
    # @see low_speed_limit
    #: Integer?
    attr_accessor :low_speed_time

    # @return [Integer, nil] the average transfer speed in bytes per second that the transfer should be below
    #    during `low_speed_time` seconds for libcurl to consider it to be too slow and abort.
    # @see low_speed_time
    #: Integer?
    attr_accessor :low_speed_limit

    # @return [Numeric, nil] how long to wait for the next piece of the response, in seconds,
    #    counted from the previous one. Unlike #timeout it does not bound the whole transfer,
    #    which makes it the one to use for streams. Connecting does not count, for a redirect's
    #    next hop neither (#connect_timeout bounds that), and sending the request body counts as
    #    activity. Defaults to nil, no limit. Exceeding it raises Patron::TimeoutError.
    # @see Patron::Request#read_timeout=
    #: (Integer | Float)?
    attr_accessor :read_timeout

    # @return [#call, nil] callable object that will be called with 4 arguments
    #    during request/response execution - `dltotal`, `dlnow`, `ultotal`, `ulnow`.
    #    All these arguments are in bytes. Returning `false` from the callback aborts the
    #    request with Patron::Aborted.
    #: untyped
    attr_accessor :progress_callback

    # Create a new Session object for performing requests.
    #
    # @param options [Hash] the writable attributes of the Session, by name
    # @yield self
    # @rbs (**untyped options) ?{ (Session) -> void } -> void
    def initialize(**options, &block)
      # The signature is not a `#:` one: Tapioca would have sorbet-runtime wrap this method, which it
      # refuses to do for one that Compat::SessionArguments, prepended, defines as well
      options = Compat.rename_options(options)
      Request.check_one_way_to_trust_cas(options)
      options.each do |attribute, value|
        public_send("#{attribute}=", value)
      end

      yield self if block_given?

      @headers ||= {}
      @headers['User-Agent'] ||= Patron.user_agent_string
      @timeout ||= 5
      @connect_timeout ||= 1
      @max_redirects ||= 5
      @auth_type ||= :basic
      @force_ipv4 ||= false
    end

    # @return [String] with the passwords, the client key, credential headers and the passwords in
    #   URLs redacted, see Request#inspect
    #: -> String
    def inspect
      shown = instance_variables.filter_map do |ivar|
        value = instance_variable_get(ivar)
        next if value.nil?
        name = ivar.to_s.delete_prefix("@").to_sym
        "#{name}=#{Request.inspect_attribute(name, value)}"
      end
      "#<#{self.class} #{shown.join(' ')}>"
    end

    # Turn on cookie handling for this session, storing them in memory by
    # default or in +file+ if specified. The `file` must be readable and
    # writable. Calling multiple times will add more files.
    #
    # @todo the cookie jar and cookie file path options should be split
    # @param file_path[String] path to an existing cookie jar file, or nil to store cookies in memory
    # @return self
    #: (?String? file_path) -> self
    def handle_cookies(file_path = nil)
      if file_path
        path = Pathname(file_path).expand_path

        if !File.exist?(file_path) && !File.writable?(path.dirname)
          raise ArgumentError, "Can't create file #{path} (permission error)"
        elsif File.exist?(file_path) && !File.writable?(file_path)
          raise ArgumentError, "Can't read or write file #{path} (permission error)"
        end
      else
        path = nil
      end

      # libcurl reads the cookie file and, when the path is not empty, also writes the jar back to it
      set_cookie_file(@cookie_file_path = path.to_s)
      self
    end

    # Enable libcurl's verbose output.
    #
    # @param destination [IO, String, nil] an IO to write to, a path to a file to write to, or `nil` for `$stderr`
    # @return self
    #: (?(IO | String)? destination) -> self
    def enable_debug(destination = nil)
      @debug_io = case destination
      when nil then $stderr
      when ->(d) { d.respond_to?(:write) } then destination
      else File.open(destination.to_s, 'wb').tap { |f| f.sync = true }
      end
      set_debug_io(@debug_io)
      self
    end

    # Retrieve the contents of the specified `url` optionally sending the
    # specified headers. If the +base_url+ varaible is set then it is prepended
    # to the +url+ parameter. Any custom headers are merged with the contents
    # of the +headers+ instance variable. The results are returned in a
    # Response object.
    # Notice: this method doesn't accept any `data` argument: if you need to send a request body
    # with a GET request, when using ElasticSearch for example, please, use the #request method.
    #
    # @param url[String] the URL to fetch
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, ?Hash[untyped, untyped] headers) -> Response
    def get(url, headers = {})
      request(:get, url, headers)
    end

    # Retrieve the contents of the specified +url+ as with #get, but the
    # content at the URL is downloaded directly into the specified file. The body is streamed
    # into the file through one reused buffer, see #stream.
    #
    # Note that when using this option, the Response object will have ++nil++ as the body, and you
    # will need to read your target file for access to the body string).
    #
    # @param url[String] the URL to fetch
    # @param filename[String] path to the file to save the response body in
    # @return [Patron::Response]
    #: (String url, String filename, ?Hash[untyped, untyped] headers) -> Response
    def get_file(url, filename, headers = {})
      request(:get, url, headers, file: filename)
    end

    # Same as #get but performs a HEAD request.
    #
    # @see #get
    # @param url[String] the URL to fetch
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, ?Hash[untyped, untyped] headers) -> Response
    def head(url, headers = {})
      request(:head, url, headers)
    end

    # Same as #get but performs a DELETE request.
    #
    # Notice: this method doesn't accept any `data` argument: if you need to send data with
    # a delete request (as might be needed for ElasticSearch), please, use the #request method.
    #
    # @param url[String] the URL to fetch
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, ?Hash[untyped, untyped] headers) -> Response
    def delete(url, headers = {})
      request(:delete, url, headers)
    end

    # Uploads the passed `data` to the specified `url` using an HTTP PUT. Note that
    # unline ++post++, a Hash is not accepted as the ++data++ argument.
    #
    # @param url[String] the URL to fetch
    # @param data[#to_s, #to_path, #read] an object that can be converted to a String
    #   to create the request body, that responds to #to_path to upload the
    #   entire request body from that file, or that responds to #read to stream
    #   the request body from it (see Request#upload_data=)
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, untyped data, ?Hash[untyped, untyped] headers) -> Response
    def put(url, data, headers = {})
      request(:put, url, headers, data: data)
    end

    # Uploads the passed `data` to the specified `url` using an HTTP PATCH. Note that
    # unline ++post++, a Hash is not accepted as the ++data++ argument.
    #
    # @param url[String] the URL to fetch
    # @param data[#to_s, #to_path, #read] an object that can be converted to a String
    #   to create the request body, that responds to #to_path to upload the
    #   entire request body from that file, or that responds to #read to stream
    #   the request body from it (see Request#upload_data=)
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, untyped data, ?Hash[untyped, untyped] headers) -> Response
    def patch(url, data, headers = {})
      request(:patch, url, headers, data: data)
    end

    # Uploads the contents of `file` to the specified `url` using an HTTP PUT. The file will be
    # sent "as-is" without any multipart encoding.
    #
    # @param url[String] the URL to fetch
    # @param filename[String] path to the file to be uploaded
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, String filename, ?Hash[untyped, untyped] headers) -> Response
    def put_file(url, filename, headers = {})
      request(:put, url, headers, file: filename)
    end

    # Uploads the passed `data` to the specified `url` using an HTTP POST.
    #
    # @param url[String] the URL to fetch
    # @param data[Hash, #to_s, #to_path, #read] a Hash of form fields/values,
    #   or an object that can be converted to a String
    #   to create the request body, an object that responds to #to_path to upload the
    #   entire request body from that file, or one that responds to #read to stream
    #   the request body from it (see Request#upload_data=)
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, untyped data, ?Hash[untyped, untyped] headers) -> Response
    def post(url, data, headers = {})
      data, headers = form_encode(data, headers)
      request(:post, url, headers, data: data)
    end

    # Uploads the contents of `file` to the specified `url` using an HTTP POST.
    # The file will be sent "as-is" without any multipart encoding.
    #
    # @param url[String] the URL to fetch
    # @param filename[String] path to the file to be uploaded
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, String filename, ?Hash[untyped, untyped] headers) -> Response
    def post_file(url, filename, headers = {})
      request(:post, url, headers, file: filename)
    end

    # Uploads the contents of `filename` to the specified `url` using an HTTP POST,
    # in combination with given form fields passed in `data`.
    #
    # @param url[String] the URL to fetch
    # @param data[Hash] hash of the form fields
    # @param filename[String] path to the file to be uploaded
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, Hash[untyped, untyped] data, String filename, ?Hash[untyped, untyped] headers) -> Response
    def post_multipart(url, data, filename, headers = {})
      request(:post, url, headers, data: data, file: filename, multipart: true)
    end

    # @!group WebDAV methods
    # Sends a WebDAV COPY request to the specified +url+.
    #
    # @param url[String] the URL to copy
    # @param dest[String] the URL of the COPY destination
    # @param headers[Hash] the hash of header keys to values
    # @return [Patron::Response]
    #: (String url, String dest, ?Hash[untyped, untyped] headers) -> Response
    def copy(url, dest, headers = {})
      request(:copy, url, headers.merge('Destination' => dest))
    end
    # @!endgroup

    # @!group Streaming
    # Performs a request and yields its response as a ResponseStream as soon as the head of the
    # final response has arrived, before the body. The block receives the body by reading from
    # the stream; nothing is buffered meanwhile, and a consumer that does not read holds the
    # transfer back. When the block ends before the body does (`break`, `return`, an exception)
    # the transfer is aborted and its connection closed; call ResponseStream#drain! first to keep it.
    #
    # The Session is busy for the duration of the block, so another request on it from inside
    # the block raises Patron::Error. #timeout still bounds the whole transfer and is usually
    # wanted at 0 here, with `read_timeout:` bounding the wait for each next piece instead.
    #
    # @example
    #   stats = session.stream(:get, "/events", { "Accept" => "text/event-stream" }, timeout: 0, read_timeout: 30) do |stream|
    #     raise "Unexpected #{stream.status}" unless stream.ok?
    #     stream.each_line { |line| handle(line) }
    #   end
    #   stats.complete? #=> true
    #
    # @param action[#to_s] the HTTP verb
    # @param url[String] the URL for the request
    # @param headers[Hash] headers to send along with the request
    # @param options[Hash] the same options as #request takes
    # @yieldparam stream [Patron::ResponseStream] closed once the block ends
    # @return [Patron::TransferStats] the receipt of the transfer
    # @raise [ArgumentError] without a block
    #: (Symbol | String action, String url, ?Hash[untyped, untyped] headers, **untyped options) { (ResponseStream) -> void } -> TransferStats
    def stream(action, url, headers = {}, **options, &block)
      raise ArgumentError, "Patron::Session#stream needs a block" unless block
      run_stream(build_request(action, url, headers, **options), &block).__send__(:receipt)
    end

    # Same as #stream with a GET
    #
    # @param url[String] the URL to fetch
    # @param headers[Hash] the hash of header keys to values
    # @param options[Hash] the same options as #request takes
    # @yieldparam stream [Patron::ResponseStream]
    # @return [Patron::TransferStats]
    #: (String url, ?Hash[untyped, untyped] headers, **untyped options) { (ResponseStream) -> void } -> TransferStats
    def get_stream(url, headers = {}, **options, &block)
      stream(:get, url, headers, **options, &block)
    end

    # Same as #stream with a PUT, sending `data` like #put does
    #
    # @param url[String] the URL for the request
    # @param data[#to_s, #to_path, #read] the request body, see #put
    # @param headers[Hash] the hash of header keys to values
    # @param options[Hash] the same options as #request takes
    # @yieldparam stream [Patron::ResponseStream]
    # @return [Patron::TransferStats]
    #: (String url, untyped data, ?Hash[untyped, untyped] headers, **untyped options) { (ResponseStream) -> void } -> TransferStats
    def put_stream(url, data, headers = {}, **options, &block)
      stream(:put, url, headers, **options, data: data, &block)
    end

    # Same as #stream with a POST, sending `data` like #post does: a Hash is form-encoded
    #
    # @param url[String] the URL for the request
    # @param data[Hash, #to_s, #to_path, #read] the request body, see #post
    # @param headers[Hash] the hash of header keys to values
    # @param options[Hash] the same options as #request takes
    # @yieldparam stream [Patron::ResponseStream]
    # @return [Patron::TransferStats]
    #: (String url, untyped data, ?Hash[untyped, untyped] headers, **untyped options) { (ResponseStream) -> void } -> TransferStats
    def post_stream(url, data, headers = {}, **options, &block)
      data, headers = form_encode(data, headers)
      stream(:post, url, headers, **options, data: data, &block)
    end

    # Same as #stream with a PATCH, sending `data` like #patch does
    #
    # @param url[String] the URL for the request
    # @param data[#to_s, #to_path, #read] the request body, see #patch
    # @param headers[Hash] the hash of header keys to values
    # @param options[Hash] the same options as #request takes
    # @yieldparam stream [Patron::ResponseStream]
    # @return [Patron::TransferStats]
    #: (String url, untyped data, ?Hash[untyped, untyped] headers, **untyped options) { (ResponseStream) -> void } -> TransferStats
    def patch_stream(url, data, headers = {}, **options, &block)
      stream(:patch, url, headers, **options, data: data, &block)
    end
    # @!endgroup

    # @!group Basic API methods
    # Send an HTTP request to the specified `url`.
    #
    # @param action[#to_s] the HTTP verb
    # @param url[String] the URL for the request
    # @param headers[Hash] headers to send along with the request
    # @param options[Hash] any additional Request attributes, plus `:data`, `:file`, `:multipart` and `:query`.
    #   `:data` may be a Hash, a String, or an object responding to #to_path or #read (see Request#upload_data=)
    # @see Patron::Request
    # @return [Patron::Response]
    #: (Symbol | String action, String url, ?Hash[untyped, untyped] headers, *untyped positional, **untyped options) -> Response
    def request(action, url, headers = {}, *positional, **options)
      # The 0.x positional options Hash is tolerated here rather than in a prepended module, since
      # sniffer and friends alias_method-chain this method and a prepend would recurse into the alias
      options = Compat.hash_to_keywords("Patron::Session#request with an options Hash", positional, options)
      if options[:file] && !options[:multipart] && action.to_s.casecmp?("get")
        return download(build_request(action, url, headers, **options.except(:file)), options[:file])
      end
      handle_request(build_request(action, url, headers, **options))
    end

    # Connects to the server `url` names and goes through the TLS handshake, then returns the certificates
    # the server presented, without sending a request. They are NOT verified - not against a CA, not for
    # the host name - since what they are for is to be verified by the caller, with something libcurl can
    # not do the verifying with, such as an OpenSSL::X509::Store. The connection is closed afterwards.
    # libcurl reports the certificates with most TLS backends, OpenSSL among them; with one that does not
    # the Array is empty. #cert_store does not use this: it verifies the certificates of the connection
    # each request makes.
    #
    # @param url[String] an https URL, or one relative to #base_url
    # @param options[Hash] Request attributes that bear on connecting, such as `:proxy`, `:connect_timeout`
    #   or a client certificate. `:data`, `:file`, `:multipart`, `:query` and `:cert_store` are disregarded
    # @return [Array<String>] the certificates in PEM, the server's own first, then whatever intermediates it sent
    #: (String url, **untyped options) -> Array[String]
    def peer_certificates(url, **options)
      options = options.except(:data, :file, :multipart, :query, :cert_store)
      request = build_request(:get, url, {}, **options)
      request.cert_store = nil
      handle_peer_certificates(request)
    end

    # Returns the class that will be used to build a Response
    # from a Curl call.
    #
    # Primarily useful if you need a very lightweight Response
    # object that does not have to perform all the parsing of
    # various headers/status codes. The method must return
    # a class that supports the same keyword arguments for `new`
    # as Patron::Response.
    #
    # @return [#new]
    # @see Patron::Response#initialize
    #: -> singleton(Response)
    def response_class
      ::Patron::Response
    end

    # Builds a request object that can be used by ++handle_request++
    #
    # @param action[String] the HTTP verb
    # @param url[#to_s] the addition to the base url component, or a complete URL
    # @param headers[Hash] a hash of headers, "Expect" will be automatically set to an empty string if not provided
    # @param options[Hash] any overriding options (will shadow the options from the Session object).
    #   `:data` may be a Hash, a String, or an object responding to #to_path or #read (see Request#upload_data=).
    #   The CAs to trust, given either way (`:cert_bundle_path`, `:cert_directory_path`, `:cert_bundle`, or
    #   `:cert_store`), replace the Session's, either way; given as `nil` they count as not given
    # @return [Patron::Request] the request that will be passed to ++handle_request++
    #: (Symbol | String action, String url, ?Hash[untyped, untyped] headers, **untyped options) -> Request
    def build_request(action, url, headers = {}, **options)
      # Without an empty Expect header uploads wait for a "100 Continue" that may never come
      headers = { 'Expect' => '' }.merge(self.headers).merge(headers)

      options = Compat.rename_options(options)
      options = options.reject { |name, value| CA_OPTIONS.include?(name) && value.nil? }
      Request.check_one_way_to_trust_cas(options)
      own_cas = CA_OPTIONS.any? { |name| options.key?(name) }
      attributes = REQUEST_ATTRIBUTES_FROM_SESSION.to_h do |name|
        default = own_cas && CA_OPTIONS.include?(name) ? nil : public_send(name)
        [name, options.fetch(name, default)]
      end
      Request.new(
        **attributes,
        action: action,
        url: build_url(url, options[:query]),
        headers: headers,
        multipart: options[:multipart],
        upload_data: options[:data],
        file_name: options[:file]
      )
    end
    # @!endgroup

    private

    REQUEST_ATTRIBUTES_FROM_SESSION = %i[
      automatic_content_encoding timeout connect_timeout dns_cache_timeout low_speed_time low_speed_limit
      force_ipv4 max_redirects username password proxy proxy_type no_proxy auth_type insecure ssl_version http_version
      cert_bundle_path ssl_cert ssl_cert_type ssl_key ssl_key_password ignore_content_length buffer_size
      download_byte_limit progress_callback read_timeout cert_directory_path verify_hostname client_cert client_key
      cert_bundle cert_store ciphers
    ].freeze #: Array[Symbol]
    private_constant :REQUEST_ATTRIBUTES_FROM_SESSION

    CA_OPTIONS = [*Request::LIBCURL_CA_ATTRIBUTES, :cert_store].freeze #: Array[Symbol]
    private_constant :CA_OPTIONS

    #: (untyped value) -> untyped
    def trusted_ca_source(value)
      @cert_store = nil unless value.nil?
      value
    end

    # The ensure is what aborts the transfer on break, return, raise, Thread#kill or Task#stop.
    # A transfer_start that raised has cleaned up after itself - and when it raised because
    # a stream is already open in this very fiber, transfer_finish would end that one
    #: (Request request) { (ResponseStream) -> void } -> ResponseStream
    def run_stream(request, &)
      head = stream = nil
      begin
        head = transfer_start(request)
        status, effective_url, redirect_count, header_data = head
        stream = ResponseStream.new(self, status: status, url: effective_url, redirect_count: redirect_count,
                                    header_data: header_data, default_charset: default_response_charset)
        yield stream
        stream
      ensure
        if stream
          stream.__send__(:finish)
        elsif head
          transfer_finish
        end
      end
    end

    #: (Request request, String path) -> Response
    def download(request, path)
      File.open(path, "wb") do |file|
        stream = run_stream(request) { |s| IO.copy_stream(s, file) }
        stats = stream.__send__(:receipt)
        response_class.new(url: stats.url, status: stats.status, redirect_count: stats.redirect_count,
                           header_data: stream.__send__(:header_data), body: nil,
                           default_charset: default_response_charset, timings: stats.timings)
      end
    end

    #: (untyped data, Hash[untyped, untyped] headers) -> [untyped, Hash[untyped, untyped]]
    def form_encode(data, headers)
      return [data, headers] unless data.is_a?(Hash)
      encoded = data.map { |k, v| urlencode(k.to_s) + '=' + urlencode(v.to_s) }.join('&')
      [encoded, headers.merge('Content-Type' => 'application/x-www-form-urlencoded')]
    end

    #: (untyped url, untyped query) -> String
    def build_url(url, query)
      base_url = self.base_url.to_s
      url = url.to_s
      raise ArgumentError, "Empty URL" if base_url.empty? && url.empty?

      full_url = if base_url.empty? || url.match?(%r{\A[a-z][a-z0-9+.-]*://}i)
        url
      else
        "#{base_url.delete_suffix('/')}/#{url.delete_prefix('/')}"
      end

      uri = URI.parse(full_url)
      pairs = uri.query.to_s.split('&')
      pairs += query.is_a?(Hash) ? Util.build_query_pairs_from_hash(query, true) : query.to_s.split('&')
      uri.query = pairs.empty? ? nil : pairs.join('&')
      uri.to_s
    end

    # Called from the C extension after a fork, when the libcurl handles had to be recreated
    #: -> void
    def reapply_base_options
      if (cookie_file_path = @cookie_file_path)
        set_cookie_file(cookie_file_path)
      end
      set_debug_io(@debug_io) if @debug_io
    end
  end
end
