# frozen_string_literal: true

require "faraday"
require "patron"

if Gem::Version.new(Faraday::VERSION) < Gem::Version.new("2.0")
  raise LoadError, "Patron's Faraday adapter needs Faraday 2.0 or newer, #{Faraday::VERSION} is loaded"
end

if defined?(Faraday::Patron::VERSION)
  warn "The faraday-patron gem is loaded as well as Patron's own Faraday adapter, and they define the same " \
       "Faraday::Adapter::Patron. Remove faraday-patron from your Gemfile: Patron ships the adapter now."
end

module Faraday
  class Adapter
    # The Faraday adapter for Patron, maintained alongside Patron itself. Register it by requiring
    # `patron/faraday`, then pick it with `f.adapter :patron`:
    #
    #   require "patron/faraday"
    #
    #   conn = Faraday.new("https://example.com") do |f|
    #     f.adapter :patron do |session|
    #       # Any Patron::Session setting Faraday has no option for
    #       session.http_version = "HTTPv2_TLS"
    #     end
    #   end
    #
    # Connections are kept alive between requests. A Patron::Session performs one request at a time,
    # so the adapter keeps a pool of them: a request takes an idle Session or makes a new one, and
    # gives it back when it is done. A Faraday connection can be shared by threads and by fibers,
    # each request having a Session of its own. Under a Fiber scheduler requests yield to it while
    # they wait for the network.
    #
    # The block given to `f.adapter` is called with every new Session, before it is used, and sets
    # the defaults for the requests made with it. Whatever the Faraday request or connection sets
    # explicitly (timeouts, proxy, SSL options) takes precedence over it.
    #
    # What the adapter changes from a plain Patron::Session, so that it behaves like the default
    # Net::HTTP adapter does:
    #
    # * redirects are not followed (`max_redirects` is 0): following them is the job of a middleware
    # * there is no timeout for the whole transfer. `open_timeout` (60 seconds unless set) bounds
    #   connecting, and `read_timeout` (60 seconds unless set) bounds the wait for each next piece
    #   of the response, like Net::HTTP's do. `timeout` sets both
    # * the response body is decompressed (`automatic_content_encoding`), and its Content-Encoding
    #   header removed, unless the request asks for a byte range
    # * a request body without a Content-Type header is sent without one, where libcurl would say
    #   it is a form
    # * no proxy is used unless Faraday says so. Faraday reads `http_proxy`, `https_proxy` and
    #   `no_proxy` itself, and libcurl would otherwise read them a second time and disregard
    #   `Faraday.ignore_env_proxy`
    #
    # * the response body is tagged with the charset its Content-Type names
    #
    # A Content-Encoding libcurl does not know fails the request with ConnectionFailed, where Net::HTTP
    # hands over the encoded body: turn `automatic_content_encoding` off in the block for such servers.
    # A timeout while connecting raises TimeoutError, as with most adapters other than Net::HTTP's.
    # Cookies, when the block turns them on, are kept per Session, and so per pooled connection.
    #
    # `ssl.cert_store` can be what libcurl takes natively: the path of a PEM bundle of CA certificates,
    # the path of a directory of them (hashed, as `openssl rehash` leaves it), or the PEM text of the
    # bundle. That is the way to go when you have the CAs at hand, and the same as `ca_file`/`ca_path`.
    #
    # An OpenSSL::X509::Store works too, if you really have to, although libcurl can not take one and
    # Ruby can not list what a store holds (one filled with add_path or set_default_paths only looks
    # certificates up while it verifies). Before the first request to a host the adapter
    # connects and shakes hands with it, without verifying and without sending anything, and verifies
    # the certificates the server presented against the store in Ruby. The certificates the store
    # vouched for them with (its CA, and any intermediates it supplied) then go to libcurl as the only
    # CAs to trust, and libcurl verifies every connection of the request against them as usual,
    # including the host name. They are remembered per store and host, so later requests skip the
    # extra handshake, and one that fails verification is tried once more after asking the store
    # again. With `ca_file` or `ca_path` given as well those are used and the store is not.
    #
    # Not supported: `ssl.max_version`, `ssl.ciphers`, `ssl.hostname`, `ssl.verify_depth`,
    # `request.write_timeout`, `request.bind` and parallel requests.
    class Patron < Faraday::Adapter
      DEFAULT_OPEN_TIMEOUT = 60
      DEFAULT_READ_TIMEOUT = 60

      CURLE_PEER_FAILED_VERIFICATION = 60

      # The libcurl codes of a failed TLS handshake or certificate check
      SSL_CURL_CODES = [
        35, # CURLE_SSL_CONNECT_ERROR
        53, # CURLE_SSL_ENGINE_NOTFOUND
        54, # CURLE_SSL_ENGINE_SETFAILED
        58, # CURLE_SSL_CERTPROBLEM
        59, # CURLE_SSL_CIPHER
        60, # CURLE_PEER_FAILED_VERIFICATION
        64, # CURLE_USE_SSL_FAILED
        66, # CURLE_SSL_ENGINE_INITFAILED
        77, # CURLE_SSL_CACERT_BADFILE
        80, # CURLE_SSL_SHUTDOWN_FAILED
        82, # CURLE_SSL_CRL_BADFILE
        83, # CURLE_SSL_ISSUER_ERROR
        90, # CURLE_SSL_PINNEDPUBKEYNOTMATCH
        91, # CURLE_SSL_INVALIDCERTSTATUS
        98  # CURLE_SSL_CLIENTCERT
      ].freeze

      # Under TLS 1.3 the server checks the client certificate after the handshake has completed on
      # the client's side, so a refused certificate arrives as an alert, or as the connection closing,
      # on the first read. Errors of the TLS layer on a read or a write are SSL errors, as they are
      # with Net::HTTP; a connection reset underneath is not. OpenSSL's own errors name "SSL routines"
      CURLE_SEND_ERROR = 55
      CURLE_RECV_ERROR = 56
      TLS_LAYER_ERROR_RE = /SSL routines|\balert\b|\bTLS\b/i

      TLS_VERSIONS = {
        "TLS1" => "TLSv1_0", "TLS1_0" => "TLSv1_0", "TLSV1" => "TLSv1_0", "TLSV1_0" => "TLSv1_0",
        "TLS1_1" => "TLSv1_1", "TLSV1_1" => "TLSv1_1",
        "TLS1_2" => "TLSv1_2", "TLSV1_2" => "TLSv1_2",
        "TLS1_3" => "TLSv1_3", "TLSV1_3" => "TLSv1_3"
      }.freeze

      STATUS_LINE_RE = /\A\S+\s+\d{3}\s*(.*?)\s*\z/m
      CHARSET_RE = /;\s*charset\s*=\s*"?([^";\s]+)/i

      # Idle Sessions kept for reuse. Each one holds its own connections, so a burst of concurrent
      # requests does not leave as many Sessions behind. `f.adapter :patron, max_idle_sessions: 32`
      DEFAULT_MAX_IDLE_SESSIONS = 8

      def initialize(app = nil, opts = {}, &block)
        super
        @max_idle_sessions = @connection_options.fetch(:max_idle_sessions, DEFAULT_MAX_IDLE_SESSIONS)
        @idle_sessions = []
        @sessions_lock = Mutex.new
        # OpenSSL::X509::Store => {"host:port" => the PEM CAs it verified that server with}
        @store_cas = ObjectSpace::WeakKeyMap.new
        @store_cas_lock = Mutex.new
      end

      def call(env)
        super
        connection(env) { |session| perform(session, env) }
        @app.call(env)
      end

      # Yields a Session from the pool, or returns one that the caller then owns
      #
      # @param env [Faraday::Env]
      # @return [Patron::Session, Object] the Session, or what the block returned
      def connection(env)
        session = @sessions_lock.synchronize { @idle_sessions.pop } || build_connection(env)
        return session unless block_given?

        begin
          yield session
        ensure
          @sessions_lock.synchronize { @idle_sessions.push(session) if @idle_sessions.size < @max_idle_sessions }
        end
      end

      # Makes a Session with the adapter's defaults and the configuration block applied
      #
      # @param _env [Faraday::Env]
      # @return [Patron::Session]
      def build_connection(_env)
        session = ::Patron::Session.new(
          max_redirects: 0,
          timeout: 0,
          connect_timeout: DEFAULT_OPEN_TIMEOUT,
          read_timeout: DEFAULT_READ_TIMEOUT,
          automatic_content_encoding: true
        )
        # Faraday sends a User-Agent of its own, and one a request removes should stay removed
        session.headers.delete("User-Agent")
        @config_block&.call(session)
        session
      end

      # Lets go of the idle Sessions, and with them of their connections. Sessions in use at the time go
      # back to the pool when their request is done. The adapter can still be used
      def close
        @sessions_lock.synchronize { @idle_sessions.clear }
      end

      private

      def perform(session, env)
        headers = request_headers(session, env)
        options = request_options(session, env, headers)
        if (store = cert_store(env))
          transfer_verified_by_store(session, env, headers, options, store)
        else
          transfer(session, env, headers, options)
        end
      rescue ::Patron::TimeoutError => e
        raise Faraday::TimeoutError, e
      rescue ::Patron::Aborted, ::Patron::TooManyRedirects => e
        raise Faraday::Error, e
      rescue ::Patron::Error => e
        raise Faraday::SSLError, e if ssl_error?(e)

        raise Faraday::ConnectionFailed, e
      end

      def transfer(session, env, headers, options)
        decoding = decoding?(session, env, options, headers)
        if env.stream_response?
          perform_streaming(session, env, headers, options, decoding)
        else
          response = session.request(env.method, env.url.to_s, headers, **options)
          head = response_headers(response, decoding)
          head["Content-Length"] = response.body.bytesize.to_s if decoded?(response, decoding) && head.delete("Content-Length")
          save_response(env, response.status, encoded_body(response.body, head), head, reason_phrase(response.status_line))
        end
      end

      # The store to verify the server with, when Faraday gives one and nothing that libcurl can take instead
      def cert_store(env)
        ssl = env.ssl
        return unless env.url.scheme == "https" && ssl&.cert_store
        return if ssl.verify == false || verify_none?(ssl.verify_mode) || ssl.ca_file || ssl.ca_path
        return if ca_source?(ssl.cert_store)

        ssl.cert_store
      end

      # The CAs remembered for this server may not be the ones its certificate comes from any more, so a
      # failed verification asks the store again. It fails in the handshake, before anything is sent,
      # which is what makes trying again safe
      def transfer_verified_by_store(session, env, headers, options, store)
        server = "#{env.url.host}:#{env.url.port}"
        cas = @store_cas_lock.synchronize { @store_cas[store]&.[](server) }
        remembered = !cas.nil?
        cas ||= cas_from_store(session, env, options, store, server)
        begin
          transfer(session, env, headers, options.merge(insecure: false, cacert_blob: cas))
        rescue ::Patron::Error => e
          raise unless remembered && e.curl_code == CURLE_PEER_FAILED_VERIFICATION

          cas = cas_from_store(session, env, options, store, server)
          transfer(session, env, headers, options.merge(insecure: false, cacert_blob: cas))
        end
      end

      # Verifies the certificates the server presents against the store, and returns the ones from the
      # store that the verification ended in, as PEM: the trust anchor, and intermediates the server did
      # not send itself. libcurl gets those as its CAs, so it trusts nothing the store does not
      def cas_from_store(session, env, options, store, server)
        presented = session.peer_certificates(env.url.to_s, **options).map { |pem| OpenSSL::X509::Certificate.new(pem) }
        if presented.empty?
          raise Faraday::SSLError, "libcurl did not report the certificates of #{server} " \
                                   "(#{::Patron.libcurl_version}), so ssl.cert_store can not verify them"
        end

        context = OpenSSL::X509::StoreContext.new(store, presented.first, presented.drop(1))
        unless context.verify
          raise Faraday::SSLError, "SSL certificate of #{server} failed verification against ssl.cert_store: " \
                                   "#{context.error_string} (#{context.error})"
        end

        sent = presented.map(&:to_der)
        chain = context.chain
        cas = chain.each_with_index.filter_map do |cert, i|
          cert.to_pem if i == chain.size - 1 || !sent.include?(cert.to_der)
        end.join
        @store_cas_lock.synchronize { (@store_cas[store] ||= {})[server] = cas }
        cas
      end

      # The head is given to the env before the body arrives, so that an on_data callback can look at
      # the status and the headers, which it gets as its third argument
      def perform_streaming(session, env, headers, options, decoding)
        on_data = env.request.on_data
        received = 0
        head = content_length = nil
        stats = session.stream(env.method, env.url.to_s, headers, **options) do |stream|
          head = response_headers(stream, decoding)
          # The length of the decompressed body is only known once it has all arrived
          content_length = head.delete("Content-Length") if decoded?(stream, decoding)
          env.status = stream.status
          env.reason_phrase = reason_phrase(stream.status_line)
          env.response_headers = Utils::Headers.new.update(head)
          stream.each do |chunk|
            received += chunk.bytesize
            on_data.call(chunk, received, env)
          end
        end
        on_data.call(+"", 0, env) if received.zero?
        head["Content-Length"] = received.to_s if content_length
        save_response(env, stats.status, +"", head, reason_phrase(stats.status_line))
      end

      # Patron merges the Session's headers under the request's, by exact name. A Faraday header that only
      # differs in case from one in the Session takes the Session's spelling, so that it replaces it
      # instead of both being sent
      def request_headers(session, env)
        session_names = session.headers.keys.to_h { |name| [name.to_s.downcase, name] }
        env.request_headers.to_hash.transform_keys { |name| session_names.fetch(name.to_s.downcase, name) }
      end

      # Only what Faraday sets explicitly is passed, so that the Session's own settings (the adapter's
      # defaults, and what the configuration block changed) stay in force for everything else
      def request_options(session, env, headers)
        options = {}
        unless env.body.nil?
          options[:data] = env.body
          # libcurl gives a request body without a Content-Type the form type, which Net::HTTP no longer
          # does: an empty header stops it, and is not sent
          unless [headers, session.headers].any? { |h| h.any? { |name, _| name.to_s.casecmp?("Content-Type") } }
            headers["Content-Type"] = ""
          end
        end

        request = env.request
        if (open_timeout = request_timeout(:open, request))
          options[:connect_timeout] = open_timeout
        end
        if (read_timeout = request_timeout(:read, request))
          # Patron takes nil for "no limit", where libcurl's convention for its own timeouts is 0
          options[:read_timeout] = read_timeout.to_f.positive? ? read_timeout : nil
        end

        if request.proxy
          options[:proxy] = proxy_url(request.proxy)
        elsif session.proxy.nil?
          # An empty proxy stops libcurl from reading the proxy environment variables on its own
          options[:proxy] = ""
        end

        # Decompressing a byte range would fail, since it is a piece of the compressed body
        options[:automatic_content_encoding] = false if headers.any? { |name, _| name.to_s.casecmp?("Range") }

        ssl_options(env.ssl, options) if env.url.scheme == "https" && env.ssl
        options
      end

      def ssl_options(ssl, options)
        if ssl.verify == false || verify_none?(ssl.verify_mode)
          options[:insecure] = true
        else
          options[:insecure] = false if ssl.verify == true
          options[:ssl_verify_hostname] = false if ssl.verify_hostname == false
          options[:cacert] = ssl.ca_file.to_s if ssl.ca_file
          options[:capath] = ssl.ca_path.to_s if ssl.ca_path
          ca_source_options(ssl.cert_store, options) if ca_source?(ssl.cert_store) && !ssl.ca_file && !ssl.ca_path
        end

        client_cert(ssl.client_cert, options)
        client_key(ssl.client_key, options)

        version = ssl.min_version || ssl.version
        options[:ssl_version] = tls_version(version) if version
      end

      # A cert_store libcurl can take as it is, as opposed to an OpenSSL::X509::Store
      def ca_source?(store)
        store.is_a?(String) || store.is_a?(Pathname)
      end

      # PEM text goes to libcurl from memory, a directory as its CA path, anything else as its CA file
      def ca_source_options(store, options)
        if pem?(store)
          options[:cacert_blob] = store
        elsif File.directory?(store)
          options[:capath] = store.to_s
        elsif File.file?(store)
          options[:cacert] = store.to_s
        else
          raise ArgumentError, "ssl.cert_store #{store.to_s.inspect} is neither a CA bundle, nor a directory of CAs, " \
                               "nor PEM text"
        end
      end

      def verify_none?(verify_mode)
        defined?(OpenSSL::SSL::VERIFY_NONE) && verify_mode == OpenSSL::SSL::VERIFY_NONE
      end

      # A String is a path, unless it is the certificate itself. Certificates and keys in memory go to
      # libcurl as they are, without a temporary file
      def client_cert(cert, options)
        case cert
        when nil
          nil
        when String, Pathname
          if pem?(cert)
            options[:ssl_cert_blob] = cert.to_s
            options[:ssl_cert_type] = "PEM"
          else
            options[:ssl_cert] = cert.to_s
          end
        else
          options[:ssl_cert_blob] = cert.to_pem
          options[:ssl_cert_type] = "PEM"
        end
      end

      def client_key(key, options)
        case key
        when nil
          nil
        when String, Pathname
          pem?(key) ? options[:ssl_key_blob] = key.to_s : options[:ssl_key] = key.to_s
        else
          options[:ssl_key_blob] = key.respond_to?(:private_to_pem) ? key.private_to_pem : key.to_pem
        end
      end

      def pem?(value)
        value.is_a?(String) && value.include?("-----BEGIN ")
      end

      def tls_version(version)
        if version.is_a?(Integer)
          # OpenSSL::SSL::TLS1_2_VERSION and friends: 0x0301 is TLS 1.0
          return "TLSv1_#{version - 0x0301}" if (0x0301..0x0304).cover?(version)

          raise ArgumentError, "Unsupported TLS version #{version.inspect}"
        end

        TLS_VERSIONS.fetch(version.to_s.upcase.delete_prefix(":")) do
          raise ArgumentError, "Unsupported TLS version #{version.inspect}"
        end
      end

      # Faraday has unescaped the credentials, and libcurl unescapes those in a proxy URL
      def proxy_url(proxy)
        uri = proxy.uri.dup
        if proxy.user
          uri.user = escape_userinfo(proxy.user)
          uri.password = proxy.password && escape_userinfo(proxy.password)
        end
        uri.to_s
      end

      def escape_userinfo(value)
        URI.encode_www_form_component(value).gsub("+", "%20")
      end

      # The headers as a Faraday::Utils::Headers takes them, which gives them their usual casing so that
      # they can be deleted from by name. When libcurl has decompressed the body the headers still
      # describe the compressed one, so Content-Encoding goes; Net::HTTP does the same
      def response_headers(response, decoding)
        headers = Utils::Headers.new.update(response.headers.to_h)
        headers.delete("Content-Encoding") if decoded?(response, decoding)
        headers
      end

      # libcurl decompresses with automatic_content_encoding, and Patron also turns that on when the
      # request has an Accept-Encoding that includes gzip
      def decoding?(session, env, options, headers)
        return false if env.method == :head

        options.fetch(:automatic_content_encoding) { session.automatic_content_encoding } ||
          headers.any? { |name, value| name.to_s.casecmp?("Accept-Encoding") && value.to_s.include?("gzip") }
      end

      # A 304 or a 204 has no body that could have been decompressed, and its headers describe the
      # representation stored elsewhere, so they stay as they are
      def decoded?(response, decoding)
        return false unless decoding
        return false if response.status < 200 || response.status == 204 || response.status == 304

        encoding = response.headers["Content-Encoding"]
        !encoding.nil? && !Array(encoding).all? { |e| e.to_s.strip.casecmp?("identity") }
      end

      # Tagged with the charset the Content-Type names, as Net::HTTP does; binary when there is none or
      # Ruby does not know it
      def encoded_body(body, headers)
        return body if body.nil? || body.empty?

        charset = headers["Content-Type"].to_s[CHARSET_RE, 1] or return body
        encoding = Encoding.find(charset)
        body.encoding == encoding ? body : body.dup.force_encoding(encoding)
      rescue ArgumentError
        body
      end

      def reason_phrase(status_line)
        phrase = status_line.to_s[STATUS_LINE_RE, 1]
        phrase unless phrase.nil? || phrase.empty?
      end

      def ssl_error?(error)
        SSL_CURL_CODES.include?(error.curl_code) ||
          ([CURLE_SEND_ERROR, CURLE_RECV_ERROR].include?(error.curl_code) && error.message.match?(TLS_LAYER_ERROR_RE))
      end
    end
  end
end

Faraday::Adapter.register_middleware(patron: Faraday::Adapter::Patron)
