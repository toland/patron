# frozen_string_literal: true

require 'patron/faraday'
require 'openssl'
require 'socket'
require 'stringio'
require 'tempfile'
require 'async'

# The adapter against the suite's own Puma servers. Faraday's own integration specs, which need
# httpbin and two proxies, are run by `rake faraday:integration` (see spec/faraday_integration/)
describe Faraday::Adapter::Patron do
  let(:http_url) { "http://localhost:#{HTTP_PORT}" }
  let(:https_url) { "https://localhost:#{HTTPS_PORT}" }
  let(:mtls_url) { "https://localhost:#{MTLS_PORT}" }
  let(:certs) { File.join(__dir__, 'support', 'certs') }
  let(:ca_file) { File.join(certs, 'cacert.pem') }

  def connection(url = http_url, options = {}, &config)
    Faraday.new(url, options) { |f| f.adapter :patron, &config }
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # A one-shot HTTP server writing `response` verbatim, for what Puma will not send
  def with_raw_response(response)
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      conn = server.accept
      nil while (line = conn.gets) && line != "\r\n"
      conn.write(response)
      conn.close
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
  ensure
    thread&.join(5)
    server&.close
  end

  it "is registered as :patron" do
    expect(Faraday::Adapter.lookup_middleware(:patron)).to eq(described_class)
  end

  describe "requests" do
    let(:conn) { connection }

    it "sends the method, path, query and headers" do
      response = conn.get('/test', { q: 'a b' }, 'X-Custom' => 'yes')

      echoed = readback(response.body)
      expect(echoed.request_method).to eq('GET')
      expect(echoed.fullpath).to eq('/test?q=a+b')
      expect(echoed.header['x-custom']).to eq(['yes'])
      expect(echoed.header['user-agent']).to eq(["Faraday v#{Faraday::VERSION}"])
    end

    %i[post put patch].each do |verb|
      it "sends a #{verb.upcase} body" do
        response = conn.public_send(verb, '/testpost', 'the body', 'Content-Type' => 'text/plain')

        echoed = readback(response.body)
        expect(echoed.request_method).to eq(verb.to_s.upcase)
        expect(echoed.body).to eq('the body')
      end

      it "sends an empty #{verb.upcase} body when there is none" do
        echoed = readback(conn.public_send(verb, '/test').body)

        expect(echoed.request_method).to eq(verb.to_s.upcase)
        expect(echoed.body).to eq('')
      end
    end

    it "sends a body without a Content-Type when there is none, rather than libcurl's form type" do
      conn = Faraday.new(http_url) { |f| f.adapter :patron }

      %i[post put].each do |verb|
        response = conn.run_request(verb, '/test', 'raw', nil)
        expect(readback(response.body).header).not_to have_key('content-type')
      end
    end

    it "sends one User-Agent whatever its casing, and none when the request removes it" do
      conn = connection(http_url, headers: { 'user-agent' => 'MyApp' })
      expect(readback(conn.get('/test').body).header['user-agent']).to eq(['MyApp'])

      conn = connection
      response = conn.get('/test') { |req| req.headers.delete('User-Agent') }
      expect(readback(response.body).header['user-agent']).to be_nil
    end

    it "lets a request header replace a configuration block header that differs in case" do
      conn = connection(http_url, headers: { 'x-thing' => 'faraday' }) { |session| session.headers['X-Thing'] = 'block' }

      expect(readback(conn.get('/test').body).header['x-thing']).to eq(['faraday'])
    end

    it "keeps a Content-Type the configuration block sets for bodies without one" do
      conn = connection { |session| session.headers['Content-Type'] = 'application/json' }

      expect(readback(conn.post('/test', '{}').body).header['content-type']).to eq(['application/json'])
    end

    it "sends a form-encoded body through the url_encoded middleware" do
      conn = Faraday.new(http_url) do |f|
        f.request :url_encoded
        f.adapter :patron
      end

      echoed = readback(conn.post('/testpost', name: 'Ruby', tags: %w[a b]).body)

      expect(echoed.body).to eq('name=Ruby&tags%5B%5D=a&tags%5B%5D=b')
      expect(echoed.content_type).to eq('application/x-www-form-urlencoded')
    end

    it "sends a body with a GET and a DELETE" do
      %i[get delete].each do |verb|
        response = conn.run_request(verb, '/test', 'query body', nil)

        echoed = readback(response.body)
        expect(echoed.request_method).to eq(verb.to_s.upcase)
        expect(echoed.body).to eq('query body')
      end
    end

    it "sends an OPTIONS request" do
      expect(readback(conn.options('/test').body).request_method).to eq('OPTIONS')
    end

    it "sends a HEAD request and gives an empty body" do
      response = conn.head('/test')

      expect(response.status).to eq(200)
      expect(response.body).to eq('')
      expect(response.headers['Content-Type']).to eq('application/json')
    end

    it "streams a body that responds to #read" do
      body = StringIO.new('x' * 200_000)

      echoed = readback(conn.put('/testpost', body, 'Content-Type' => 'application/octet-stream').body)

      expect(echoed.body).to eq('x' * 200_000)
    end

    it "uploads a File body from the file" do
      Tempfile.create('upload') do |file|
        file.write('from a file')
        file.flush
        file.rewind

        expect(readback(conn.post('/testpost', file, 'Content-Type' => 'text/plain').body).body).to eq('from a file')
      end
    end
  end

  describe "responses" do
    let(:conn) { connection }

    it "gives the status, the reason phrase and the headers" do
      response = conn.get('/test')

      expect(response.status).to eq(200)
      expect(response.reason_phrase).to eq('OK')
      expect(response.headers).to be_a(Faraday::Utils::Headers)
      expect(response.headers['content-type']).to eq('application/json')
      expect(response.headers['CONTENT-TYPE']).to eq('application/json')
    end

    it "keeps Content-Length on a response that was not compressed, and on a HEAD" do
      expect(conn.get('/').headers['Content-Length']).to eq('7')
      expect(conn.head('/').headers['Content-Length']).to eq('7')
    end

    it "leaves the headers of a 304 alone, since there is no body that was decompressed" do
      with_raw_response("HTTP/1.1 304 Not Modified\r\nContent-Encoding: gzip\r\nContent-Length: 1234\r\nETag: x\r\n\r\n") do |url|
        headers = connection(url).get('/').headers

        expect(headers['Content-Encoding']).to eq('gzip')
        expect(headers['Content-Length']).to eq('1234')
      end
    end

    it "tags the body with the charset of its Content-Type" do
      with_raw_response("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 2\r\n\r\n\xC3\xA9".b) do |url|
        body = connection(url).get('/').body

        expect(body.encoding).to eq(Encoding::UTF_8)
        expect(body).to eq('é')
      end
    end

    it "leaves a body binary when its charset is unknown" do
      with_raw_response("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=klingon\r\nContent-Length: 2\r\n\r\nhi") do |url|
        expect(connection(url).get('/').body.encoding).to eq(Encoding::BINARY)
      end
    end

    it "joins a header received more than once" do
      expect(conn.get('/repetitiveheader').headers['Set-Cookie']).to eq('a=1, b=2')
    end

    it "gives error statuses as responses" do
      response = conn.get('/error-with-body')

      expect(response.status).to eq(503)
      expect(response.body).not_to be_empty
    end

    it "does not follow redirects" do
      response = conn.get('/redirect')

      expect(response.status).to eq(301)
      expect(response.headers['Location']).to eq("http://localhost:#{HTTP_PORT}/test")
    end

    it "follows redirects when the configuration block says so" do
      conn = connection { |session| session.max_redirects = 2 }

      expect(readback(conn.get('/redirect').body).path).to eq('/test')
    end

    it "decompresses the body, and drops Content-Encoding and the compressed Content-Length" do
      response = conn.get('/deflate-compressed')

      expect(response.body).to start_with('Some highly compressible data')
      expect(response.headers['Content-Encoding']).to be_nil
      expect(response.headers['Content-Length']).to eq(response.body.bytesize.to_s)
    end

    it "asks for a compressed response" do
      expect(readback(conn.get('/test').body).header['accept-encoding'].first).to include('gzip')
    end

    it "does not ask for compression with a Range header" do
      echoed = readback(conn.get('/test', nil, 'Range' => 'bytes=0-1').body)

      expect(echoed.header['accept-encoding']).to be_nil
    end

    it "leaves the body compressed when compression is turned off in the configuration block" do
      conn = connection { |session| session.automatic_content_encoding = false }

      response = conn.get('/deflate-compressed', nil, 'Accept-Encoding' => 'deflate')

      expect(response.headers['Content-Encoding']).to eq('deflate')
      expect(Zlib::Inflate.inflate(response.body)).to start_with('Some highly compressible data')
    end
  end

  describe "streaming with on_data" do
    let(:conn) { connection }

    it "hands over the body in chunks, with the running total and the env" do
      chunks = []
      seen = []

      response = conn.get('/counter?lines=20000') do |req|
        req.options.on_data = proc do |chunk, total, env|
          chunks << chunk
          seen << [total, env.status, env.response_headers['Content-Type']]
        end
      end

      expect(response.status).to eq(200)
      expect(response.body).to eq('')
      expect(chunks.join).to eq((0...20_000).map { |i| format("%07d\n", i) }.join)
      expect(seen.map(&:first)).to eq(chunks.each_with_object([]) { |chunk, totals| totals << (totals.last.to_i + chunk.bytesize) })
      expect(seen.map { |s| s.drop(1) }.uniq).to eq([[200, 'text/plain']])
      expect(response.headers['Content-Length']).to eq('160000')
    end

    it "calls on_data once with an empty chunk when the body is empty" do
      streamed = []

      conn.get('/sse-no-content') { |req| req.options.on_data = proc { |chunk, total| streamed << [chunk, total] } }

      expect(streamed).to eq([['', 0]])
    end

    it "streams a decompressed body" do
      chunks = []

      response = conn.get('/deflate-compressed') { |req| req.options.on_data = proc { |chunk, _| chunks << chunk } }

      expect(chunks.join).to start_with('Some highly compressible data')
      expect(response.headers['Content-Encoding']).to be_nil
      expect(response.headers['Content-Length']).to eq(chunks.join.bytesize.to_s)
    end

    it "lets an exception from on_data through, and the connection stays usable" do
      expect do
        conn.get('/very-large') { |req| req.options.on_data = proc { raise ArgumentError, 'enough' } }
      end.to raise_error(ArgumentError, 'enough')

      expect(conn.get('/test').status).to eq(200)
    end
  end

  describe "timeouts" do
    it "raises TimeoutError when the response does not start within the timeout" do
      conn = connection(http_url, request: { timeout: 0.3 })

      expect { conn.get('/timeout?millis=2000') }.to raise_error(Faraday::TimeoutError)
    end

    it "bounds the wait for each piece of the body, not the whole transfer", :timing do
      conn = connection(http_url, request: { read_timeout: 1 })

      response = conn.get('/slow-chunks?count=6&delay=0.3')

      expect(response.status).to eq(200)
      expect(response.body.bytesize).to eq(6 * 1024)
    end

    it "does not count connecting against the read timeout", :timing do
      # Accepts the connection and never answers the TLS handshake
      server = TCPServer.new('127.0.0.1', 0)
      held = []
      acceptor = Thread.new { loop { held << server.accept } rescue nil }
      conn = connection("https://127.0.0.1:#{server.addr[1]}", request: { open_timeout: 1.5, read_timeout: 0.2 })

      started = monotonic
      expect { conn.get('/') }.to raise_error(Faraday::TimeoutError) { |e| expect(e.message).not_to match(/read timeout/i) }
      expect(monotonic - started).to be > 1.2
    ensure
      server&.close
      acceptor&.join(1)
      held&.each(&:close)
    end

    it "lets a request override the connection timeout" do
      conn = connection(http_url, request: { timeout: 0.2 })

      expect(conn.get('/timeout?millis=500') { |req| req.options.timeout = 5 }.status).to eq(200)
    end

    it "does not count a slow upload against the read timeout", :timing do
      slow_body = Class.new do
        def initialize = @chunks = Array.new(6) { 'x' * 1024 }
        def size = 6 * 1024

        def read(length = nil, buffer = nil)
          chunk = @chunks.shift or return nil
          sleep 0.2
          buffer ? buffer.replace(chunk) : chunk
        end
      end.new
      conn = connection(http_url, request: { read_timeout: 0.5 })

      echoed = readback(conn.put('/testpost', slow_body, 'Content-Type' => 'application/octet-stream').body)

      expect(echoed.body.bytesize).to eq(6 * 1024)
    end
  end

  describe "errors" do
    it "raises ConnectionFailed when the connection is refused" do
      expect { connection('http://127.0.0.1:1').get('/') }.to raise_error(Faraday::ConnectionFailed) { |e|
        expect(e.wrapped_exception).to be_a(Patron::ConnectionFailed)
      }
    end

    it "raises ConnectionFailed when the host does not resolve" do
      expect { connection('http://patron-test.invalid').get('/') }.to raise_error(Faraday::ConnectionFailed)
    end

    it "raises Faraday::Error when the configuration block aborts a download" do
      conn = connection { |session| session.download_byte_limit = 1024 }

      expect { conn.get('/very-large') }.to raise_error(Faraday::Error) { |e|
        expect(e).not_to be_a(Faraday::ConnectionFailed)
        expect(e.wrapped_exception).to be_a(Patron::DownloadLimitExceeded)
      }
    end
  end

  describe "ssl" do
    it "rejects a certificate it can not verify" do
      expect { connection(https_url).get('/test') }.to raise_error(Faraday::SSLError)
    end

    it "verifies the certificate against ca_file" do
      expect(connection(https_url, ssl: { ca_file: ca_file }).get('/test').status).to eq(200)
    end

    it "verifies the certificate against ca_path" do
      Dir.mktmpdir do |dir|
        cert = OpenSSL::X509::Certificate.new(File.read(ca_file))
        File.write(File.join(dir, format('%08x.0', cert.subject.hash)), cert.to_pem)

        expect(connection(https_url, ssl: { ca_path: dir }).get('/test').status).to eq(200)
      end
    end

    it "does not verify with verify: false or VERIFY_NONE" do
      expect(connection(https_url, ssl: { verify: false }).get('/test').status).to eq(200)
      expect(connection(https_url, ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).get('/test').status).to eq(200)
    end

    it "lets verify: true override an insecure configuration block" do
      conn = connection(https_url, ssl: { verify: true }) { |session| session.insecure = true }

      expect { conn.get('/test') }.to raise_error(Faraday::SSLError)
    end

    it "checks the host name unless verify_hostname is false" do
      url = "https://127.0.0.1:#{HTTPS_PORT}"

      expect { connection(url, ssl: { ca_file: ca_file }).get('/test') }.to raise_error(Faraday::SSLError, /127\.0\.0\.1/)
      expect(connection(url, ssl: { ca_file: ca_file, verify_hostname: false }).get('/test').status).to eq(200)
    end

    it "requires a TLS version with min_version" do
      %i[TLS1_2 TLSv1_2].each do |version|
        expect(connection(https_url, ssl: { ca_file: ca_file, min_version: version }).get('/test').status).to eq(200)
      end
      expect(connection(https_url, ssl: { ca_file: ca_file, min_version: OpenSSL::SSL::TLS1_2_VERSION }).get('/test').status).to eq(200)
      expect { connection(https_url, ssl: { min_version: :SSL3 }).get('/test') }.to raise_error(ArgumentError, /SSL3/)
    end

    describe "client certificates" do
      let(:cert) { OpenSSL::X509::Certificate.new(File.read(File.join(certs, 'client_cert.pem'))) }
      let(:key) { OpenSSL::PKey.read(File.read(File.join(certs, 'client_key.pem')), 'patron') }

      # Puma refuses with a TLS alert or by resetting the connection, whichever wins the race; a reset is
      # not an SSL error, the same as with Net::HTTP. Faraday's integration specs check the alert
      it "is refused by the server without one" do
        expect { connection(mtls_url, ssl: { ca_file: ca_file }).get('/peercert') }.to raise_error { |e|
          expect(e).to be_a(Faraday::SSLError).or be_a(Faraday::ConnectionFailed)
        }
      end

      it "presents a certificate and key given as OpenSSL objects, without writing them to disk" do
        conn = connection(mtls_url, ssl: { ca_file: ca_file, client_cert: cert, client_key: key })

        expect(conn.get('/peercert').body).to include('CN=patron-test-client')
      end

      it "presents a certificate and key given as PEM strings" do
        conn = connection(mtls_url, ssl: { ca_file: ca_file, client_cert: cert.to_pem, client_key: key.private_to_pem })

        expect(conn.get('/peercert').body).to include('CN=patron-test-client')
      end

      it "presents a certificate and key given as paths" do
        conn = connection(mtls_url, ssl: { ca_file: ca_file, client_cert: File.join(certs, 'client_cert.pem'),
                                           client_key: File.join(certs, 'client_key.pem') }) do |session|
          session.ssl_key_password = 'patron'
        end

        expect(conn.get('/peercert').body).to include('CN=patron-test-client')
      end
    end

    describe "cert_store" do
      it "takes the path of a CA bundle, as libcurl does" do
        expect(connection(https_url, ssl: { cert_store: ca_file }).get('/test').status).to eq(200)
        expect(connection(https_url, ssl: { cert_store: Pathname(ca_file) }).get('/test').status).to eq(200)
      end

      it "takes a directory of hashed CA certificates" do
        Dir.mktmpdir do |dir|
          cert = OpenSSL::X509::Certificate.new(File.read(ca_file))
          File.write(File.join(dir, format('%08x.0', cert.subject.hash)), cert.to_pem)

          expect(connection(https_url, ssl: { cert_store: dir }).get('/test').status).to eq(200)
        end
      end

      it "takes the PEM text of a CA bundle" do
        expect(connection(https_url, ssl: { cert_store: File.read(ca_file) }).get('/test').status).to eq(200)
      end

      it "verifies against nothing else when given a path to another CA" do
        Dir.mktmpdir do |dir|
          other = File.join(dir, 'other.pem')
          File.write(other, File.read(File.join(certs, 'client_ca.pem')))

          expect { connection(https_url, ssl: { cert_store: other }).get('/test') }.to raise_error(Faraday::SSLError)
        end
      end

      it "refuses a path that is not there" do
        expect { connection(https_url, ssl: { cert_store: '/nonexistent/ca.pem' }).get('/test') }
          .to raise_error(ArgumentError, /cert_store/)
      end

      let(:ca) { OpenSSL::X509::Certificate.new(File.read(ca_file)) }
      let(:store) { OpenSSL::X509::Store.new.tap { |store| store.add_cert(ca) } }

      it "verifies the certificate against a store the CA was added to" do
        expect(connection(https_url, ssl: { cert_store: store }).get('/test').status).to eq(200)
      end

      it "verifies the certificate against a store that read the CA from a file or a directory" do
        file_store = OpenSSL::X509::Store.new.tap { |store| store.add_file(ca_file) }
        expect(connection(https_url, ssl: { cert_store: file_store }).get('/test').status).to eq(200)

        Dir.mktmpdir do |dir|
          File.write(File.join(dir, format('%08x.0', ca.subject.hash)), ca.to_pem)
          path_store = OpenSSL::X509::Store.new.tap { |store| store.add_path(dir) }
          expect(connection(https_url, ssl: { cert_store: path_store }).get('/test').status).to eq(200)
        end
      end

      it "rejects a certificate the store does not vouch for, without sending the request" do
        expect_any_instance_of(::Patron::Session).not_to receive(:handle_request)
        conn = connection(https_url, ssl: { cert_store: OpenSSL::X509::Store.new })

        expect { conn.get('/test') }.to raise_error(Faraday::SSLError, /cert_store/)
      end

      it "does not trust what libcurl trusts by default instead" do
        default_store = OpenSSL::X509::Store.new.tap(&:set_default_paths)

        expect { connection(https_url, ssl: { cert_store: default_store }).get('/test') }.to raise_error(Faraday::SSLError)
      end

      it "checks the host name unless verify_hostname is false" do
        url = "https://127.0.0.1:#{HTTPS_PORT}"

        expect { connection(url, ssl: { cert_store: store }).get('/test') }.to raise_error(Faraday::SSLError, /127\.0\.0\.1/)
        expect(connection(url, ssl: { cert_store: store, verify_hostname: false }).get('/test').status).to eq(200)
      end

      it "hands a store to the Session as its cert_store, and a path to libcurl" do
        seen = []
        allow_any_instance_of(::Patron::Session).to receive(:request).and_wrap_original do |original, *args, **options|
          seen << options.slice(:cert_store, :cacert)
          original.call(*args, **options)
        end

        expect(connection(https_url, ssl: { cert_store: store }).get('/test').status).to eq(200)
        expect(connection(https_url, ssl: { cert_store: ca_file }).get('/test').status).to eq(200)
        expect(seen).to eq([{ cert_store: store }, { cacert: ca_file }])
      end

      it "lets a store from Faraday replace a CA file from the configuration block" do
        conn = connection(https_url, ssl: { cert_store: OpenSSL::X509::Store.new }) { |session| session.cacert = ca_file }

        expect { conn.get('/test') }.to raise_error(Faraday::SSLError, /cert_store/)
      end

      it "presents the client certificate in the handshake that fetches the server's certificates" do
        cert = OpenSSL::X509::Certificate.new(File.read(File.join(certs, 'client_cert.pem')))
        key = OpenSSL::PKey.read(File.read(File.join(certs, 'client_key.pem')), 'patron')
        conn = connection(mtls_url, ssl: { cert_store: store, client_cert: cert, client_key: key })

        expect(conn.get('/peercert').body).to include('CN=patron-test-client')
      end

      it "tunnels the handshake through the proxy Faraday gives" do
        with_connect_proxy do |proxy|
          conn = connection(https_url, proxy: "http://#{proxy}", ssl: { cert_store: store })

          expect(conn.get('/test').status).to eq(200)
        end
      end

      it "uses ca_file instead when it is given as well" do
        conn = connection(https_url, ssl: { cert_store: OpenSSL::X509::Store.new, ca_file: ca_file })

        expect(conn.get('/test').status).to eq(200)
      end
    end
  end

  describe "proxies" do
    it "tunnels HTTPS through the proxy Faraday gives" do
      with_connect_proxy do |proxy|
        conn = connection(https_url, proxy: "http://#{proxy}", ssl: { ca_file: ca_file })

        expect(conn.get('/test').status).to eq(200)
      end
    end

    it "does not let libcurl pick a proxy from the environment by itself" do
      original = ENV.to_h.slice('http_proxy', 'HTTP_PROXY')
      ENV['http_proxy'] = ENV['HTTP_PROXY'] = 'http://127.0.0.1:1'
      Faraday.ignore_env_proxy = true

      expect(connection.get('/test').status).to eq(200)
    ensure
      Faraday.ignore_env_proxy = false
      %w[http_proxy HTTP_PROXY].each { |name| original.key?(name) ? ENV[name] = original[name] : ENV.delete(name) }
    end

    it "keeps a proxy set by the configuration block when Faraday has none" do
      conn = connection { |session| session.proxy = 'http://127.0.0.1:1' }

      expect { conn.get('/test') }.to raise_error(Faraday::ConnectionFailed)
    end
  end

  describe "sessions" do
    it "calls the configuration block with every new Session, and reuses them" do
      configured = []
      conn = connection { |session| configured << session }

      3.times { conn.get('/test') }

      expect(configured.size).to eq(1)
    end

    it "keeps the connection alive between requests" do
      log = StringIO.new
      conn = connection { |session| session.enable_debug(log) }

      2.times { conn.get('/test') }

      expect(log.string).to match(/Re-?using existing/)
    end

    it "serves several threads at once, each request with a Session of its own" do
      configured = Queue.new
      conn = connection { |session| configured << session }

      statuses = 4.times.map { Thread.new { conn.get('/timeout?millis=300').status } }.map(&:value)

      expect(statuses).to eq([200] * 4)
      expect(configured.size).to eq(4)
    end

    it "overlaps requests from fibers under a Fiber scheduler", :fibers, :timing do
      conn = connection
      started = monotonic

      statuses = Async do |task|
        4.times.map { task.async { conn.get('/timeout?millis=1000').status } }.map(&:wait)
      end.wait

      expect(statuses).to eq([200] * 4)
      expect(monotonic - started).to be < 3
    end

    it "keeps no more idle Sessions than max_idle_sessions" do
      configured = Queue.new
      conn = Faraday.new(http_url) { |f| f.adapter(:patron, max_idle_sessions: 1) { |session| configured << session } }

      3.times.map { Thread.new { conn.get('/timeout?millis=300') } }.each(&:join)
      2.times { conn.get('/test') }

      expect(configured.size).to eq(3)
      expect(conn.builder.app.instance_variable_get(:@idle_sessions).size).to eq(1)
    end

    it "is usable after #close" do
      conn = connection
      conn.get('/test')
      conn.close

      expect(conn.get('/test').status).to eq(200)
    end
  end
end
