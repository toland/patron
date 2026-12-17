# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'
require 'openssl'
require 'pathname'
require 'stringio'
require 'cgi'

describe Patron::Session, :session do

  around(:each) do |example|
    Dir.mktmpdir('patron') do |dir|
      @tmpdir = dir
      example.run
    end
  end

  before(:each) do
    @session = Patron::Session.new
    @session.connect_timeout = 10 # the first TLS handshake with both ends under valgrind blows the 1 s default
    @session.base_url = "https://localhost:#{HTTPS_PORT}"
    @session.insecure = true
  end

  it "should retrieve a url with :get" do
    response = @session.get("/test")
    body = readback(response.body)
    expect(body.request_method).to be == "GET"
  end

  it "should download content with :get and a file path" do
    tmpfile = File.join(@tmpdir, "patron_test.json")
    response = @session.get_file "/test", tmpfile
    expect(response.body).to be_nil
    body = readback(File.open(tmpfile).read)
    expect(body.request_method).to be == "GET"
    FileUtils.rm tmpfile
  end

  # See https://github.com/curl/curl/issues/788
  # Basically any HTTPS operation crashes on OSX with securetransport-enabled libCURL
  it "should download content in a forked subprocess" do
    # To trigger the bug, we need to perform a request in the master process first
    tmpfile = File.join(@tmpdir, "patron_test.json")
    @session.get_file "/test", tmpfile
    FileUtils.rm tmpfile
    
    # and this one segfaults
    pid = fork do
      response = @session.get_file "/test", tmpfile
      expect(response.body).to be_nil
      body = readback(File.open(tmpfile).read)
      expect(body.request_method).to be == "GET"
      FileUtils.rm tmpfile
    end
    
    exit_pid, status = Process.wait2(pid)
    expect(status.exitstatus).to be_zero
  end
  
  it "should download correctly(md5 ok) with get_file" do
    tmpfile = File.join(@tmpdir, "picture")
    response = @session.get_file "/picture", tmpfile
    expect(response.body).to be_nil
    expect(File.size(File.join(__dir__, "support", "pic.png"))).to be == File.size(tmpfile)
    FileUtils.rm tmpfile
  end

  it "should include custom headers in a request" do
    response = @session.get("/test", {"User-Agent" => "PatronTest"})
    body = readback(response.body)
    expect(body.header["user-agent"]).to be == ["PatronTest"]
  end

  it "should merge custom headers with session headers" do
    @session.headers["X-Test"] = "Testing"
    response = @session.get("/test", {"User-Agent" => "PatronTest"})
    body = readback(response.body)
    expect(body.header["user-agent"]).to be == ["PatronTest"]
    expect(body.header["x-test"]).to be == ["Testing"]
  end

  it "should raise an exception on timeout" do
    @session.timeout = 1
    expect {
      @session.get("/timeout?millis=1100")
    }.to raise_error(Patron::TimeoutError)
  end

  it "should follow redirects by default" do
    @session.max_redirects = 1
    response = @session.get("/redirect")
    body = readback(response.body)
    expect(response.status).to be == 200
    expect(body.path).to be == "/test"
  end

  it "should include redirect count in response" do
    @session.max_redirects = 1
    response = @session.get("/redirect")
    expect(response.redirect_count).to be == 1
  end

  it "should not follow redirects when configured to do so" do
    @session.max_redirects = 0
    response = @session.get("/redirect")
    expect(response.status).to be == 301
    expect(response.body).to be_empty
  end

  it "should retrieve URL metadata with :head" do
    response = @session.head("/test")
    expect(response.status).to be == 200
    expect(response.body).to be_empty
    expect(response.headers).to_not be_empty
  end

  it "should send a delete request with :delete" do
    response = @session.delete("/test")
    body = readback(response.body)
    expect(body.request_method).to be == "DELETE"
  end

  it "should send a COPY request with :copy" do
    response = @session.copy("/test", "/test2")
    body = readback(response.body)
    expect(body.request_method).to be == "COPY"
  end

  it "should include a Destination header in COPY requests" do
    response = @session.copy("/test", "/test2")
    body = readback(response.body)
    expect(body.header['destination'].first).to be == "/test2"
  end

  it "should upload data with :get" do
    data = "upload data"
    response = @session.request(:get, "/test", {}, :data => data)
    body = readback(response.body)
    expect(body.request_method).to be == "GET"
    expect(body.header['content-length']).to be == [data.size.to_s]
  end

  it "should upload data with :put" do
    data = "upload data"
    response = @session.put("/test", data)
    body = readback(response.body)
    expect(body.request_method).to be == "PUT"
    expect(body.header['content-length']).to be == [data.size.to_s]
  end

  it "should raise when no data is provided to :put" do
    expect { @session.put("/test", nil) }.to raise_error(ArgumentError)
  end

  it "should upload a file with :put" do
    response = @session.put_file("/test", "LICENSE")
    body = readback(response.body)
    expect(body.request_method).to be == "PUT"
  end

  it "should raise when no file is provided to :put" do
    expect { @session.put_file("/test", nil) }.to raise_error(ArgumentError)
  end

  it "should upload a file with :put using chunked transfer-encoding" do
    # Transfer-Encoding is a hop-by-hop header (RFC 7230 3.3.1): a conformant server
    # decodes the chunked framing and never exposes the header to the application, so
    # we capture the raw request to assert how Patron actually frames the upload.
    captured = capture_request(ssl: true) do |url|
      session = Patron::Session.new
      session.base_url = url
      session.insecure = true
      session.timeout = 5
      session.put_file("/test", "LICENSE")
    end
    expect(captured.request_line).to start_with("PUT ")
    expect(captured.headers["transfer-encoding"]).to be == "chunked"
    expect(captured.headers).to_not have_key("content-length")
    expect(captured.body.bytesize).to be == File.size("LICENSE")
  end

  it "should upload data with :post" do
    data = "upload data"
    response = @session.post("/test", data)
    body = readback(response.body)
    expect(body.request_method).to be == "POST"
    expect(body.header['content-length']).to be == [data.size.to_s]
  end

  it "should post a hash of arguments as a urlencoded form" do
    data = {:foo => 123, 'baz' => '++hello world++'}
    response = @session.post("/testpost", data)
    body = readback(response.body)
    expect(body['content_type']).to be == "application/x-www-form-urlencoded"
    expect(body['body']).to match(/baz=%2B%2Bhello%20world%2B%2B/)
    expect(body['body']).to match(/foo=123/)
  end

  it "should raise when no data is provided to :post" do
    expect { @session.post("/test", nil) }.to raise_error(ArgumentError)
  end

  it "should upload a file with :post" do
    response = @session.post_file("/test", "LICENSE")
    body = readback(response.body)
    expect(body.request_method).to be == "POST"
  end

  it "should upload a multipart with :post" do
    response = @session.post_multipart("/test", { :test_data => "123" }, { :test_file => "LICENSE" } )
    body = readback(response.body)
    expect(body.request_method).to be == "POST"
  end

  it "should raise when no file is provided to :post" do
    expect { @session.post_file("/test", nil) }.to raise_error(ArgumentError)
  end

  it "should upload a file with :post using chunked transfer-encoding" do
    # See the :put counterpart above: Transfer-Encoding is hop-by-hop and invisible
    # to the application, so we capture the raw request to assert the framing.
    captured = capture_request(ssl: true) do |url|
      session = Patron::Session.new
      session.base_url = url
      session.insecure = true
      session.timeout = 5
      session.post_file("/test", "LICENSE")
    end
    expect(captured.request_line).to start_with("POST ")
    expect(captured.headers["transfer-encoding"]).to be == "chunked"
    expect(captured.headers).to_not have_key("content-length")
    expect(captured.body.bytesize).to be == File.size("LICENSE")
  end

  it "should handle cookies if set" do
    @session.handle_cookies
    response = @session.get("/setcookie").body
    expect(readback(response).header['cookie'].first).to be == "session_id=foo123"
  end

  it "should not handle cookies by default" do
    response = @session.get("/setcookie").body
    expect(readback(response).header).to_not include('cookie')
  end

  it "should raise exception if cookie store is not writable or readable" do
    expect { @session.handle_cookies("/trash/clash/foo") }.to raise_error(ArgumentError)
  end

  it "should work with multiple threads" do
    threads = []
    3.times do
      threads << Thread.new do
        session = Patron::Session.new
        session.base_url = "https://localhost:#{HTTPS_PORT}"
        session.insecure = true
        session.post_file("/test", "LICENSE")
      end
    end
    threads.each {|t| t.join }
  end

  it "should fail when insecure mode is off" do
    expect {
      @session.insecure = nil
      response = @session.get("/test")
    }.to raise_error(Patron::Error)
  end

  it "should work when insecure mode is off but certificate is supplied" do
    @session.insecure = nil
    @session.cert_bundle_path = File.join(__dir__, 'support', 'certs', 'cacert.pem')
    response = @session.get("/test")
    body = readback(response.body)
    expect(body.request_method).to be == "GET"
  end

  it "accepts a certificate for another host name with verify_hostname false, still checking the CA" do
    @session.insecure = nil
    @session.base_url = "https://127.0.0.1:#{HTTPS_PORT}"
    expect { @session.get("/test") }.to raise_error(Patron::Error)

    @session.verify_hostname = false
    expect { @session.get("/test") }.to raise_error(Patron::Error) # no CA to verify against

    @session.cert_bundle_path = File.join(__dir__, 'support', 'certs', 'cacert.pem')
    expect(@session.get("/test").status).to eq(200)

    @session.verify_hostname = nil
    expect { @session.get("/test") }.to raise_error(Patron::Error, /127\.0\.0\.1/)
  end

  it "verifies against a directory of CA certificates given as cert_directory_path" do
    cert = OpenSSL::X509::Certificate.new(File.read(File.join(__dir__, 'support', 'certs', 'cacert.pem')))
    File.write(File.join(@tmpdir, format('%08x.0', cert.subject.hash)), cert.to_pem)
    @session.insecure = nil
    @session.cert_directory_path = @tmpdir

    expect(@session.get("/test").status).to eq(200)
  end

  it "verifies against CA certificates given in memory as cert_bundle" do
    @session.insecure = nil
    @session.cert_bundle = File.read(File.join(__dir__, 'support', 'certs', 'cacert.pem'))
    begin
      response = @session.get("/test")
    rescue Patron::Error => e
      # libcurl's GnuTLS backend did not take CAs from memory as of 7.88, and that has to be said plainly
      raise unless e.message.match?(/cert_bundle needs .*\(GnuTLS.* to cert_bundle_path instead/)
      skip e.message
    end
    expect(response.status).to eq(200)

    other_ca = File.read(File.join(__dir__, 'support', 'certs', 'client_ca.pem'))
    expect { @session.request(:get, "/test", {}, cert_bundle: other_ca) }.to raise_error(Patron::Error)
  end

  it "hands over the certificates the server presents, unverified, without sending a request" do
    @session.insecure = nil
    certificates = @session.peer_certificates("/test")

    expect(certificates.map { |pem| OpenSSL::X509::Certificate.new(pem) })
      .to eq([OpenSSL::X509::Certificate.new(File.read(File.join(__dir__, 'support', 'certs', 'cacert.pem')))])
    # The Session is free for a request afterwards
    expect(@session.request(:get, "/test", {}, insecure: true).status).to eq(200)
  end

  describe "the two ways to trust CAs" do
    let(:ca_file) { File.join(__dir__, 'support', 'certs', 'cacert.pem') }
    let(:other_ca) { File.join(__dir__, 'support', 'certs', 'client_ca.pem') }
    let(:store) { OpenSSL::X509::Store.new.tap { |s| s.add_file(ca_file) } }

    before { @session.insecure = nil }

    it "clears the CA file, directory and blob when a store is assigned" do
      @session.cert_bundle_path = ca_file
      @session.cert_directory_path = @tmpdir
      @session.cert_bundle = File.read(ca_file)

      @session.cert_store = store

      expect([@session.cert_bundle_path, @session.cert_directory_path, @session.cert_bundle]).to eq([nil, nil, nil])
      expect(@session.cert_store).to equal(store)
      expect(@session.get("/test").status).to eq(200)
    end

    it "clears the store when a CA file, directory or blob is assigned" do
      { cert_bundle_path: ca_file, cert_directory_path: @tmpdir, cert_bundle: File.read(ca_file) }.each do |writer, value|
        @session.cert_store = store
        @session.public_send(:"#{writer}=", value)

        expect(@session.cert_store).to be_nil
        expect(@session.public_send(writer)).to eq(value)
      end
    end

    it "does not clear anything when nil is assigned" do
      @session.cert_bundle_path = ca_file
      @session.cert_store = nil
      expect(@session.cert_bundle_path).to eq(ca_file)

      @session.cert_store = store
      @session.cert_bundle_path = nil
      expect(@session.cert_store).to equal(store)
    end

    it "keeps the CA file and directory together, as libcurl does" do
      @session.cert_bundle_path = ca_file
      @session.cert_directory_path = @tmpdir
      expect([@session.cert_bundle_path, @session.cert_directory_path]).to eq([ca_file, @tmpdir])
    end

    it "takes only a store as cert_store, and no store as cert_bundle_path" do
      expect { @session.cert_store = ca_file }.to raise_error(TypeError, /cert_bundle_path/)
      expect { @session.cert_bundle_path = store }.to raise_error(TypeError, /cert_store=/)
      expect { @session.cert_directory_path = store }.to raise_error(TypeError, /cert_store=/)
    end

    it "refuses both ways at once in Session.new and in a request" do
      expect { Patron::Session.new(cert_bundle_path: ca_file, cert_store: store) }.to raise_error(ArgumentError, /either/)
      expect { @session.request(:get, "/test", {}, cert_bundle_path: ca_file, cert_store: store) }.to raise_error(ArgumentError, /either/)
    end

    it "lets a request's own way replace the Session's other way" do
      @session.cert_bundle_path = other_ca
      expect { @session.get("/test") }.to raise_error(Patron::Error)
      expect(@session.request(:get, "/test", {}, cert_store: store).status).to eq(200)

      @session.cert_store = OpenSSL::X509::Store.new
      expect { @session.get("/test") }.to raise_error(Patron::CertificateVerificationError)
      expect(@session.request(:get, "/test", {}, cert_bundle_path: ca_file).status).to eq(200)
    end

    describe "under cacert, the name cert_bundle_path had in Patron 1.1" do
      before { Ractor.current[:patron_compat_warned] = nil }

      def warnings
        original = $stderr
        $stderr = StringIO.new
        yield
        $stderr.string
      ensure
        $stderr = original
      end

      it "reads and writes cert_bundle_path, warning once and naming the caller" do
        output = warnings do
          @session.cacert = ca_file
          expect(@session.cacert).to eq(ca_file)
          expect(@session.cert_bundle_path).to eq(ca_file)
        end
        expect(output.scan("cacert is deprecated, use cert_bundle_path instead").size).to eq(1)
        expect(output).to include("session_ssl_spec.rb")
        expect(@session.get("/test").status).to eq(200)
      end

      it "is taken by Session.new, Request.new and a request, and warns once" do
        output = warnings do
          expect(Patron::Session.new(cacert: ca_file).cert_bundle_path).to eq(ca_file)
          expect(Patron::Request.new(cacert: ca_file).cert_bundle_path).to eq(ca_file)
          expect(Patron::Request.new.tap { |r| r.cacert = ca_file }.cacert).to eq(ca_file)
          @session.cert_bundle_path = other_ca
          expect(@session.request(:get, "/test", {}, cacert: ca_file).status).to eq(200)
          expect(@session.get_stream("/test", cacert: ca_file) { |stream| stream.drain! }.status).to eq(200)
        end
        expect(output.scan("cacert is deprecated").size).to eq(1)
      end

      it "takes part in the two ways to trust CAs" do
        warnings do
          @session.cert_store = OpenSSL::X509::Store.new
          @session.cacert = ca_file
          expect(@session.cert_store).to be_nil
          expect { @session.cacert = store }.to raise_error(TypeError, /cert_bundle_path takes/)

          expect { Patron::Session.new(cacert: ca_file, cert_store: store) }.to raise_error(ArgumentError, /either/)
          expect { @session.request(:get, "/test", {}, cacert: ca_file, cert_store: store) }
            .to raise_error(ArgumentError, /either/)
          expect { Patron::Session.new(cacert: ca_file, cert_bundle_path: ca_file) }.to raise_error(ArgumentError, /twice/)

          @session.cert_store = OpenSSL::X509::Store.new
          expect(@session.request(:get, "/test", {}, cacert: ca_file).status).to eq(200)
        end
      end
    end

    it "takes the request's own cert_store, and nil there as not given" do
      @session.cert_store = OpenSSL::X509::Store.new
      expect(@session.build_request(:get, "/test", {}, cert_store: store).cert_store).to equal(store)
      expect(@session.build_request(:get, "/test", {}, cert_store: nil).cert_store).to equal(@session.cert_store)
      expect { @session.request(:get, "/test", {}, cert_store: nil) }.to raise_error(Patron::CertificateVerificationError)

      @session.cert_bundle_path = ca_file
      expect(@session.build_request(:get, "/test", {}, cert_bundle_path: nil).cert_bundle_path).to eq(ca_file)
      request = @session.build_request(:get, "/test", {}, cert_store: store)
      expect([request.cert_bundle_path, request.cert_store]).to eq([nil, store])
    end

    it "refuses a request's cert_store that is not a store" do
      expect(@session).not_to receive(:handle_request)
      [false, ca_file, 42].each do |value|
        expect { @session.request(:get, "/test", {}, cert_store: value) }.to raise_error(TypeError, /OpenSSL::X509::Store/)
      end
    end

    it "has Request take a cert_store too, as the other way to trust CAs" do
      expect(Patron::Request.new(cert_store: store).cert_store).to equal(store)
      expect { Patron::Request.new(cert_store: store, cert_bundle: File.read(ca_file)) }.to raise_error(ArgumentError, /either/)
      expect { Patron::Request.new(cert_store: "nope") }.to raise_error(TypeError)

      request = Patron::Request.new(cert_bundle_path: ca_file)
      request.cert_store = store
      expect(request.cert_bundle_path).to be_nil
      request.cert_directory_path = @tmpdir
      expect(request.cert_store).to be_nil
    end
  end

  describe "verifying with a cert_store" do
    let(:ca_file) { File.join(__dir__, 'support', 'certs', 'cacert.pem') }
    let(:key) { "store-#{rand(1 << 40)}" }

    def store_of(*files, &verify_callback)
      OpenSSL::X509::Store.new.tap do |store|
        files.each { |file| store.add_file(file) }
        store.verify_callback = verify_callback if verify_callback
      end
    end

    # How many requests reached /count?key= on the server at `port`
    def hits(port: HTTPS_PORT, scheme: "https")
      Patron::Session.new(insecure: true, connect_timeout: 10).get("#{scheme}://localhost:#{port}/hits?key=#{key}").body.to_i
    end

    def redirect_to(url) = "/redirect-to?url=#{CGI.escape(url)}"

    before { @session.insecure = nil }

    it "verifies the server with the store, and then sends the request" do
      @session.cert_store = store_of(ca_file)
      expect(@session.get("/count?key=#{key}").body).to eq("GET 1")
      expect(hits).to eq(1)
    end

    it "raises CertificateVerificationError from a store that refuses the server, which the request never reaches" do
      @session.cert_store = store_of(OtherCA::CA_FILE)
      expect { @session.get("/count?key=#{key}") }
        .to raise_error(Patron::CertificateVerificationError, /localhost:#{HTTPS_PORT} failed verification against cert_store/)
      expect { @session.post("/count?key=#{key}", "body") }.to raise_error(Patron::CertificateVerificationError)
      expect(hits).to eq(0)
    end

    it "sends a POST once" do
      @session.cert_store = store_of(ca_file)
      expect(@session.post("/count?key=#{key}", "body").body).to eq("POST 1")
      expect(hits).to eq(1)
    end

    it "verifies the next hop of a redirect with the store as well" do
      @session.cert_store = store_of(ca_file)
      to_other = redirect_to("https://localhost:#{OTHER_CA_PORT}/count?key=#{key}")

      expect { @session.get("https://localhost:#{HTTPS_PORT}#{to_other}") }
        .to raise_error(Patron::CertificateVerificationError, /localhost:#{OTHER_CA_PORT} failed verification/)
      expect { @session.post("http://localhost:#{HTTP_PORT}#{to_other}", "body") }
        .to raise_error(Patron::CertificateVerificationError, /localhost:#{OTHER_CA_PORT}/)
      expect(hits(port: OTHER_CA_PORT)).to eq(0)

      @session.cert_store = store_of(ca_file, OtherCA::CA_FILE)
      response = @session.post("https://localhost:#{HTTPS_PORT}#{to_other}", "body")
      expect([response.status, response.body, response.redirect_count]).to eq([200, "POST 1", 1])
      expect(@session.get("http://localhost:#{HTTP_PORT}#{to_other}").body).to eq("GET 2")
    end

    it "lets a plain HTTP hop through, with nothing to verify on it" do
      @session.cert_store = OpenSSL::X509::Store.new
      expect(@session.get("http://localhost:#{HTTP_PORT}/test").status).to eq(200)
      expect { @session.get(redirect_to("http://localhost:#{HTTP_PORT}/test")) }
        .to raise_error(Patron::CertificateVerificationError)
    end

    it "asks the store on every request, so that a change to it counts from the next one on" do
      refuse = false
      calls = 0
      store = store_of(ca_file) { |ok, _context| calls += 1; refuse ? false : ok }
      @session.cert_store = store

      2.times { expect(@session.get("/count?key=#{key}").status).to eq(200) }
      expect(calls).to be >= 2
      refuse = true
      expect { @session.get("/count?key=#{key}") }.to raise_error(Patron::CertificateVerificationError)
      refuse = false
      store.add_file(OtherCA::CA_FILE)
      expect(@session.get("https://localhost:#{OTHER_CA_PORT}/count?key=#{key}").status).to eq(200)
      expect(hits).to eq(2)
    end

    it "keeps nothing a Session#dup would share" do
      calls = 0
      @session.cert_store = store_of(ca_file) { |ok, _context| calls += 1; ok }
      expect(@session.get("/test").status).to eq(200)
      copy = @session.dup
      expect { copy.get("/test") }.to change { calls }
      expect { @session.get("/test") }.to change { calls }
    end

    it "checks that the certificate is issued for the host, unless verify_hostname is false" do
      @session.cert_store = store_of(ca_file)
      @session.base_url = "https://127.0.0.1:#{HTTPS_PORT}"
      expect { @session.get("/count?key=#{key}") }
        .to raise_error(Patron::CertificateVerificationError, /is not issued for 127\.0\.0\.1.*verify_hostname/)
      expect(hits).to eq(0)

      @session.verify_hostname = false
      expect(@session.get("/count?key=#{key}").status).to eq(200)
      expect(@session.request(:get, "https://127.0.0.1:#{OTHER_CA_PORT}/test", {}, cert_store: store_of(OtherCA::CA_FILE)).status)
        .to eq(200)
    end

    it "verifies a chain the server sends no more of than its own certificate" do
      @session.cert_store = store_of(OtherCA::CA_FILE)
      expect(@session.get("https://localhost:#{OTHER_CA_PORT}/test").status).to eq(200)
    end

    it "turns an exception while verifying into a CertificateVerificationError, with it as the cause" do
      @session.cert_store = store_of(ca_file)
      allow(OpenSSL::X509::StoreContext).to receive(:new).and_raise(OpenSSL::X509::StoreError, "store blew up")
      expect { @session.get("/count?key=#{key}") }.to raise_error(Patron::CertificateVerificationError, /store blew up/) { |e|
        expect(e.cause).to be_a(OpenSSL::X509::StoreError)
      }
      expect(hits).to eq(0)
    end

    it "streams through the same check" do
      @session.cert_store = store_of(ca_file)
      expect(@session.get_stream("/count?key=#{key}") { |stream| expect(stream.read).to eq("GET 1") }.status).to eq(200)
      expect(@session.post_stream("/count?key=#{key}", "body") { |stream| stream.drain! }.status).to eq(200)

      @session.cert_store = store_of(OtherCA::CA_FILE)
      expect { @session.get_stream("/count?key=#{key}") { |stream| stream.drain! } }
        .to raise_error(Patron::CertificateVerificationError)
      expect { @session.get_file("/count?key=#{key}", File.join(@tmpdir, "out")) }
        .to raise_error(Patron::CertificateVerificationError)
      expect(hits).to eq(2)
    end

    it "verifies the server at the other end of a CONNECT proxy" do
      with_connect_proxy do |proxy|
        @session.proxy = proxy
        @session.cert_store = store_of(ca_file)
        expect(@session.get("/count?key=#{key}").body).to eq("GET 1")

        @session.cert_store = store_of(OtherCA::CA_FILE)
        expect { @session.get("/count?key=#{key}") }.to raise_error(Patron::CertificateVerificationError)
      end
      expect(hits).to eq(1)
    end

    it "is left out of insecure requests" do
      @session.cert_store = OpenSSL::X509::Store.new
      expect(@session.request(:get, "/test", {}, insecure: true).status).to eq(200)
    end

    it "does not hand its connections to other requests, nor take theirs" do
      expect(@session.request(:get, "https://localhost:#{OTHER_CA_PORT}/test", {}, insecure: true).status).to eq(200)

      # The insecure connection to the other server is still in the Session's connection cache, and
      # libcurl would take it for the redirect's next hop if it could - with the certificates of the
      # connection before it as CURLINFO_CERTINFO
      @session.cert_store = store_of(ca_file)
      expect { @session.request(:get, redirect_to("https://localhost:#{OTHER_CA_PORT}/test"), {}, verify_hostname: false) }
        .to raise_error(Patron::CertificateVerificationError, /localhost:#{OTHER_CA_PORT} failed verification/)
      expect(@session.get("/test").status).to eq(200)
      expect(@session.request(:get, "/test", {}, cert_bundle_path: ca_file).status).to eq(200)
    end
  end

  describe "checking what the TLS attributes are given" do
    let(:certs) { File.join(__dir__, 'support', 'certs') }
    let(:ca_file) { File.join(certs, 'cacert.pem') }
    let(:pem) { File.read(ca_file) }

    it "takes PEM text as cert_bundle, and nil to unset it" do
      @session.cert_bundle = pem
      expect(@session.cert_bundle).to eq(pem)
      @session.cert_bundle = nil
      expect(@session.cert_bundle).to be_nil
    end

    it "refuses a cert_bundle that is not a String, pointing at what takes it" do
      expect { @session.cert_bundle = 42 }.to raise_error(TypeError, /PEM text.*not Integer.*cert_bundle_path.*cert_directory_path.*cert_store/)
      expect { @session.cert_bundle = Pathname(ca_file) }.to raise_error(ArgumentError, /not a path - give ".*cacert\.pem" to cert_bundle_path/)
      expect { @session.cert_bundle = OpenSSL::X509::Store.new }.to raise_error(TypeError, /cert_store=/)
    end

    it "refuses a path as cert_bundle, naming the attribute it goes to" do
      expect { @session.cert_bundle = ca_file }.to raise_error(ArgumentError, /not a path - give ".*cacert\.pem" to cert_bundle_path/)
      expect { @session.cert_bundle = certs }.to raise_error(ArgumentError, /give the directory ".*certs" to cert_directory_path/)
    end

    it "refuses DER as cert_bundle, saying how to convert it" do
      der = OpenSSL::X509::Certificate.new(pem).to_der
      expect { @session.cert_bundle = der }
        .to raise_error(ArgumentError, /looks like DER.*OpenSSL::X509::Certificate\.new\(der\)\.to_pem/)
    end

    it "refuses text with no PEM certificate in it as cert_bundle" do
      expect { @session.cert_bundle = "not a certificate" }
        .to raise_error(ArgumentError, /-----BEGIN CERTIFICATE-----.*no certificate in this; for a path/)
      expect { @session.cert_bundle = File.read(File.join(certs, 'client_key.pem')) }
        .to raise_error(ArgumentError, /no certificate in this/)
    end

    it "checks cert_bundle in Session.new, Request.new and a request, before anything is sent" do
      expect { Patron::Session.new(cert_bundle: "nope") }.to raise_error(ArgumentError, /cert_bundle takes/)
      expect { Patron::Request.new(cert_bundle: ca_file) }.to raise_error(ArgumentError, /cert_bundle_path/)
      expect { Patron::Request.new.cert_bundle = 42 }.to raise_error(TypeError)
      expect(@session).not_to receive(:handle_request)
      expect { @session.request(:get, "/test", {}, cert_bundle: ca_file) }.to raise_error(ArgumentError, /cert_bundle_path/)
      expect { @session.get_stream("/test", cert_bundle: "nope") { } }.to raise_error(ArgumentError, /cert_bundle takes/)
    end

    it "refuses PEM text as cert_bundle_path or cert_directory_path, pointing at cert_bundle" do
      expect { @session.cert_bundle_path = pem }.to raise_error(ArgumentError, /path to a PEM file.*not PEM text - give the PEM text to cert_bundle/)
      expect { @session.cert_directory_path = pem }.to raise_error(ArgumentError, /path to a directory.*give the PEM text to cert_bundle/)
      expect { Patron::Request.new(cert_bundle_path: pem) }.to raise_error(ArgumentError, /cert_bundle/)
      expect { @session.request(:get, "/test", {}, cert_directory_path: pem) }.to raise_error(ArgumentError, /cert_bundle/)
      Ractor.current[:patron_compat_warned] = { cacert: true }
      expect { @session.cacert = pem }.to raise_error(ArgumentError, /cert_bundle_path takes the path/)
    end

    it "does not check that a CA path exists, leaving that to libcurl" do
      @session.cert_bundle_path = "/does/not/exist.pem"
      @session.cert_directory_path = Pathname("/does/not/exist")
      expect(@session.cert_directory_path).to eq(Pathname("/does/not/exist"))
    end

    it "refuses a path as client_cert or client_key, pointing at ssl_cert and ssl_key" do
      cert_file = File.join(certs, 'client_cert.pem')
      expect { @session.client_cert = cert_file }.to raise_error(ArgumentError, /not a path to it - give ".*client_cert\.pem" to ssl_cert/)
      expect { @session.client_cert = Pathname(cert_file) }.to raise_error(ArgumentError, /to ssl_cert/)
      expect { @session.client_key = File.join(certs, 'client_key.pem') }.to raise_error(ArgumentError, /to ssl_key/)
      expect { Patron::Request.new(client_key: Pathname(cert_file)) }.to raise_error(ArgumentError, /to ssl_key/)
    end

    it "refuses a CA path, a client certificate or a key that is neither a String nor a Pathname" do
      expect { @session.cert_bundle_path = 42 }
        .to raise_error(TypeError, /cert_bundle_path takes the path to a PEM file of CA certificates as a String or a Pathname, not Integer/)
      expect { @session.cert_directory_path = :certs }.to raise_error(TypeError, /cert_directory_path takes .* not Symbol/)
      expect { @session.client_cert = 42 }.to raise_error(TypeError, /client_cert takes the client certificate .* as a String, not Integer/)
      expect { Patron::Request.new(client_key: 42) }.to raise_error(TypeError, /client_key takes the private key/)
      expect(@session).not_to receive(:handle_request)
      expect { @session.request(:get, "/test", {}, cert_bundle_path: 42) }.to raise_error(TypeError)
    end

    it "tells a path from a PKCS#12 client_cert whichever comes first, it or ssl_cert_type" do
      Dir.chdir(certs) do
        expect { Patron::Session.new(ssl_cert_type: "P12", client_cert: "client.p12") }.to raise_error(ArgumentError, /to ssl_cert/)
        expect { Patron::Session.new(client_cert: "client.p12", ssl_cert_type: "P12") }.to raise_error(ArgumentError, /to ssl_cert/)
      end
      p12 = File.binread(File.join(certs, 'client.p12'))
      expect(Patron::Session.new(client_cert: p12).client_cert).to eq(p12)
    end

    it "takes the certificate and key themselves as client_cert and client_key, PEM or PKCS#12" do
      @session.client_cert = File.read(File.join(certs, 'client_cert.pem'))
      @session.client_key = File.read(File.join(certs, 'client_key.pem'))
      @session.ssl_cert_type = "P12"
      @session.client_cert = File.binread(File.join(certs, 'client.p12'))
      expect(@session.client_cert).to eq(File.binread(File.join(certs, 'client.p12')))
    end
  end

  it "should allow to specify insecure mode per-request" do
    @session.insecure = false
    expect {
      @session.request(:get, "/test", {}, insecure: true)
    }.not_to raise_error
    expect {
      @session.request(:get, "/test", {})
    }.to raise_error(Patron::Error)
  end

  it "should work with different SSL versions" do
    ['TLSv1', 'TLSv1_2'].each do |version|
      @session.ssl_version = version
      response = @session.get("/test")
      expect(response.status).to be == 200
    end
  end

  it "should raise when an unsupported or unknown SSL version is requested" do
    ['something', 1].each do |version|
      @session.ssl_version = version
      expect {
        @session.get("/test")
      }.to raise_error(Patron::UnsupportedSSLVersion)
    end
  end

  it "should work with different HTTP versions" do
    ['HTTPv1_0','HTTPv1_1'].each do |version|
      @session.http_version = version
      response = @session.get("/test")
      expect(response.status).to be == 200
    end
  end

  it "should raise when an unsupported or unknown HTTP version is requested" do
    ['something', 1].each do |version|
      @session.http_version = version
      expect {
        @session.get("/test")
      }.to raise_error(Patron::UnsupportedHTTPVersion)
    end
  end

  # ------------------------------------------------------------------------
  describe "choosing the cipher suites with ciphers" do
    let(:certs) { File.join(__dir__, 'support', 'certs') }

    # A one-shot TLS 1.2 server answering 200, giving the cipher suite it agreed on - TLS 1.3 suites are
    # not what ciphers chooses
    def negotiated_cipher
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.cert = OpenSSL::X509::Certificate.new(File.read(File.join(certs, 'cacert.pem')))
      ctx.key = OpenSSL::PKey.read(File.read(File.join(certs, 'privkey.pem')))
      ctx.max_version = OpenSSL::SSL::TLS1_2_VERSION
      server = OpenSSL::SSL::SSLServer.new(TCPServer.new('127.0.0.1', 0), ctx)
      cipher = nil
      thread = Thread.new do
        conn = server.accept
        cipher = conn.cipher.first
        nil while (line = conn.gets) && line != "\r\n"
        conn.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        conn.close
      rescue OpenSSL::SSL::SSLError, IOError
        nil # a handshake the client gave up on, or no connection at all
      end
      yield "https://localhost:#{server.to_io.addr[1]}/"
      cipher
    ensure
      thread&.join(5)
      server&.close
    end

    it "offers only the suites given, as a String or an Array" do
      @session.ciphers = "ECDHE-RSA-AES128-GCM-SHA256"
      expect(negotiated_cipher { |url| @session.get(url) }).to eq("ECDHE-RSA-AES128-GCM-SHA256")

      @session.ciphers = ["ECDHE-RSA-AES256-GCM-SHA384", "!aNULL"]
      expect(negotiated_cipher { |url| @session.get(url) }).to eq("ECDHE-RSA-AES256-GCM-SHA384")
    end

    it "lets a request choose its own" do
      @session.ciphers = "ECDHE-RSA-AES128-GCM-SHA256"
      cipher = negotiated_cipher { |url| @session.request(:get, url, {}, ciphers: "ECDHE-RSA-AES256-GCM-SHA384") }

      expect(cipher).to eq("ECDHE-RSA-AES256-GCM-SHA384")
    end

    it "fails the handshake when the server has none of them, and raises for a list the backend can not use" do
      @session.ciphers = "ECDHE-ECDSA-AES128-GCM-SHA256" # the server's key is RSA
      expect { negotiated_cipher { |url| @session.get(url) } }.to raise_error(Patron::Error)

      @session.ciphers = "NO-SUCH-CIPHER"
      expect { @session.get("/test") }.to raise_error(Patron::Error) { |e| expect(e.curl_code).to eq(59) }
    end

    it "takes only a String or an Array" do
      expect { @session.request(:get, "/test", {}, ciphers: 1) }.to raise_error(TypeError, /ciphers/)
    end
  end

  describe 'when debug is enabled' do
    it 'it should not clobber stderr' do
      rdev = STDERR.stat.rdev

      @session.enable_debug
      expect(STDERR.stat.rdev).to be == rdev

      @session.enable_debug
      expect(STDERR.stat.rdev).to be == rdev
    end
  end

  describe 'with a server that requires a client certificate' do
    let(:certs) { File.join(__dir__, 'support', 'certs') }

    # libcurl's GnuTLS backend reports any client certificate it can't load as CURLE_SSL_CONNECT_ERROR
    let(:gnutls) { Patron.libcurl_version.include?('GnuTLS') }

    def refused_by_server
      raise_error { |e|
        expect(e).to be_kind_of(Patron::Error)
        expect(e).not_to be_kind_of(Patron::ClientCertificateError)
        expect(e).not_to be_kind_of(Patron::TimeoutError)
      }
    end

    before(:each) do
      @session.base_url = "https://localhost:#{MTLS_PORT}"
      @session.insecure = false
      @session.cert_bundle_path = File.join(certs, 'cacert.pem')
    end

    it "presents a PKCS#12 client certificate" do
      @session.ssl_cert = File.join(certs, 'client.p12')
      @session.ssl_cert_type = 'P12'
      @session.ssl_key_password = 'patron'
      response = @session.get("/peercert")
      expect(response.status).to be == 200
      expect(response.body).to include('CN=patron-test-client')
    end

    it "presents a PEM client certificate with a separate encrypted key" do
      @session.ssl_cert = File.join(certs, 'client_cert.pem')
      @session.ssl_cert_type = 'PEM'
      @session.ssl_key = File.join(certs, 'client_key.pem')
      @session.ssl_key_password = 'patron'
      response = @session.get("/peercert")
      expect(response.status).to be == 200
      expect(response.body).to include('CN=patron-test-client')
    end

    it "accepts the client certificate as a per-request option" do
      response = @session.request(:get, "/peercert", {},
        ssl_cert: File.join(certs, 'client.p12'), ssl_cert_type: 'P12', ssl_key_password: 'patron')
      expect(response.body).to include('CN=patron-test-client')
    end

    it "accepts Pathnames for the certificate and key and a Symbol for the type" do
      @session.cert_bundle_path = Pathname(certs).join('cacert.pem')
      @session.ssl_cert = Pathname(certs).join('client_cert.pem')
      @session.ssl_cert_type = :PEM
      @session.ssl_key = Pathname(certs).join('client_key.pem')
      @session.ssl_key_password = 'patron'
      response = @session.get("/peercert")
      expect(response.body).to include('CN=patron-test-client')
    end

    it "does not leak a failed request's options into the next one" do
      @session.ssl_cert = File.join(certs, 'client.p12')
      @session.ssl_cert_type = 'P12'
      @session.ssl_key_password = 'patron'
      expect {
        @session.request(:get, "/test", {'X-Leaked' => 'yes'}, proxy_type: :not_a_proxy_type)
      }.to raise_error(TypeError)

      body = readback(@session.get("/test").body)
      expect(body.header).not_to have_key('x-leaked')
    end

    it "raises ClientCertificateError when the key password is wrong" do
      skip "GnuTLS does not tell this apart from a handshake failure" if gnutls
      @session.ssl_cert = File.join(certs, 'client.p12')
      @session.ssl_cert_type = 'P12'
      @session.ssl_key_password = 'wrong'
      expect { @session.get("/peercert") }.to raise_error(Patron::ClientCertificateError)
    end

    it "raises ClientCertificateError when the certificate file does not exist" do
      skip "GnuTLS does not tell this apart from a handshake failure" if gnutls
      @session.ssl_cert = File.join(certs, 'nonexistent.p12')
      @session.ssl_cert_type = 'P12'
      @session.ssl_key_password = 'patron'
      expect { @session.get("/peercert") }.to raise_error(Patron::ClientCertificateError)
    end

    it "fails when the server does not trust the client certificate" do
      @session.ssl_cert = File.join(certs, 'rogue_client.p12')
      @session.ssl_cert_type = 'P12'
      @session.ssl_key_password = 'patron'
      expect { @session.get("/peercert") }.to refused_by_server
    end

    it "presents a certificate and key given as blobs instead of paths" do
      skip "libcurl's GnuTLS backend does not take them from memory" if gnutls
      @session.client_cert = File.read(File.join(certs, 'client_cert.pem'))
      @session.ssl_cert_type = 'PEM'
      @session.client_key = File.read(File.join(certs, 'client_key.pem'))
      @session.ssl_key_password = 'patron'
      expect(@session.get("/peercert").body).to include('CN=patron-test-client')
    end

    it "presents a PKCS#12 blob" do
      skip "libcurl's GnuTLS backend does not take them from memory" if gnutls
      response = @session.request(:get, "/peercert", {},
        client_cert: File.binread(File.join(certs, 'client.p12')), ssl_cert_type: 'P12', ssl_key_password: 'patron')
      expect(response.body).to include('CN=patron-test-client')
    end

    # Which libcurl error it is depends on the version: CURLE_SSL_CERTPROBLEM (a ClientCertificateError)
    # for most, another code on Ubuntu's 8.5 and Homebrew's. What matters is that it raises instead of crashing
    it "raises for an encrypted key from memory without its password, rather than crash" do
      skip "libcurl's GnuTLS backend does not take them from memory" if gnutls
      @session.client_cert = File.read(File.join(certs, 'client_cert.pem'))
      @session.client_key = File.read(File.join(certs, 'client_key.pem'))
      expect { @session.get("/peercert") }.to raise_error(Patron::Error, /private key|key file|PEM/i)
      expect { @session.request(:get, "/peercert", {}, client_key: nil, client_cert: File.read(File.join(certs, 'client_key.pem'))) }
        .to raise_error(Patron::Error, /private key|key file|PEM/i)
    end

    it "refuses a client certificate or key from memory with libcurl's GnuTLS backend, which would leave them out" do
      skip "only GnuTLS leaves them out" unless gnutls
      expect { @session.request(:get, "/peercert", {}, client_cert: File.read(File.join(certs, 'client_cert.pem'))) }
        .to raise_error(Patron::ClientCertificateError, /client_cert needs .*GnuTLS.* to ssl_cert instead/)
      expect { @session.request(:get, "/peercert", {}, client_key: File.read(File.join(certs, 'client_key.pem'))) }
        .to raise_error(Patron::ClientCertificateError, /client_key needs .*GnuTLS.* to ssl_key instead/)
    end

    it "fails when no client certificate is presented" do
      # Depending on the TLS version the server rejects us either during or right after the handshake
      expect { @session.get("/peercert") }.to refused_by_server
    end
  end
end
