# frozen_string_literal: true

require 'timeout'

require 'fileutils'
require 'securerandom'
require 'stringio'
require 'tempfile'

describe Patron::Session, :session do

  before(:each) do
    @session = Patron::Session.new
    @session.base_url = "http://localhost:#{HTTP_PORT}"
  end

  context 'when trying a non-HTTP(s) URL' do
    forbidden_protos = %w( smb tftp imap smtp telnet dict ftp sftp scp file gopher )
    forbidden_protos.each do |forbidden_proto|
      it "should deny a #{forbidden_proto.upcase} request" do
        expect {
          @session.base_url = '%s://localhost' % forbidden_proto
          @session.get('')
        }.to raise_error(Patron::UnsupportedProtocol)
      end
    end
  end
  
  it 'does not follow a redirect to a non-HTTP/HTTPS URL' do
    # The "/evil-redirect" servlet tries to do a redirect to SMTP,
    # which can lead to exploits. By default, libCURL will just follow
    # that redirect.
    expect {
      @session.get('/evil-redirect')
    }.to raise_error(Patron::UnsupportedProtocol)
  end
  
  it "should work when forcing ipv4" do
    @session.force_ipv4 = true
    expect { @session.get("/test") }.to_not raise_error
  end
  
  describe '.escape and #escape' do
    it 'makes escape() and unescape() available on the class' do
      string = "foo~bar baz/"
      escaped = described_class.escape(string)
      unescaped = described_class.unescape(escaped)
      expect(unescaped).to be == string
    end
    
    it "should escape and unescape strings symetrically" do
      string = "foo~bar baz/"
      escaped = @session.escape(string)
      unescaped = @session.unescape(escaped)
      expect(unescaped).to be == string
    end
  
    it "should make e and unescape strings symetrically" do
      string = "foo~bar baz/"
      escaped = @session.escape(string)
      unescaped = @session.unescape(escaped)
      expect(unescaped).to be == string
    end
  end
  
  it "should raise an error when passed an invalid action" do
    expect { @session.request("not a verb", "/test", {}) }.to raise_error(ArgumentError)
  end

  it "should raise an error when no URL is provided" do
    @session.base_url = nil
    expect {@session.get(nil)}.to raise_error(ArgumentError)
  end

  it "should retrieve a url with :get" do
    response = @session.get("/test")
    body = readback(response.body)
    expect(body.request_method).to be == "GET"
  end

  it "should expose curl's cumulative transfer timings" do
    timings = @session.get("/test").timings

    expect(timings.keys).to contain_exactly(
      :namelookup, :connect, :appconnect, :pretransfer, :starttransfer, :redirect, :total
    )
    expect(timings.values).to all(be_a(Float).and(be >= 0))
    expect(timings[:namelookup]).to be <= timings[:connect]
    expect(timings[:connect]).to be <= timings[:starttransfer]
    expect(timings[:starttransfer]).to be <= timings[:total]
    expect(timings[:total]).to be > 0
  end

  it "should use full base url" do
    @session.base_url = "http://localhost:#{HTTP_PORT}/api/v1"
    response = @session.get("/test")
    expect(response.url).to be == "http://localhost:#{HTTP_PORT}/api/v1/test"
  end

  it 'should ignore #base_url when a full URL is provided' do
    @session.base_url = "http://example.com:123"
    expect { @session.get("http://localhost:#{HTTP_PORT}/test") }.to_not raise_error(URI::InvalidURIError)
  end

  it "should download content with :get and a file path" do
    tf = Tempfile.new
    tf.close
    tmpfile = tf.path

    response = @session.get_file "/test", tmpfile
    expect(response.body).to be_nil
    body = readback(File.open(tmpfile).read)
    expect(body.request_method).to be == "GET"
  end

  it "should download correctly(md5 ok) with get_file" do
    tf = Tempfile.new
    tf.close
    tmpfile = tf.path

    response = @session.get_file "/picture", tmpfile
    expect(response.body).to be_nil
    expect(File.size(File.join(__dir__, "support", "pic.png"))).to be == File.size(tmpfile)
  end

  it "should follow a 307 redirect with Range headers" do
    tf = Tempfile.new
    tf.close
    tmpfile = tf.path

    response = @session.get_file "/redirect-to-picture", tmpfile, {'Range' => 'bytes=0-3'}
    expect(response.body).to be_nil
    expect(File.size(tmpfile)).to eq(4)
  end

  it "downloads a very large file" do
    tf = Tempfile.new
    tf.close
    tmpfile = tf.path

    @session.get_file "/very-large", tmpfile
    expect(File.size(tmpfile)).to eq(15 * 1024 * 1024)
  end

  it "raises an exception if the download body limit is exceeded when using direct-to-file download" do
    tf = Tempfile.new
    tf.close
    tmpfile = tf.path

    @session.download_byte_limit = 1024
    @session.buffer_size = 1024
    expect {
      @session.get_file "/very-large", tmpfile
    }.to raise_error(Patron::Error)
    # On Ruby 2.x Patron::Aborted takes precedence, but
    # on 1.9 it will be Patron::PartialFileError, so we cannot match on exception.
    #
    # Not clear why, but Patron (or libCURL, or the two in combination)
    # may fetch more bytes than we permit it to - for example,
    # on Darwin the limit is respected exactly, while on Linux in GH actions
    # it does retrieve substantially more.
    # The URL we are hitting is serving a file that is 15 megabytes. On Linux
    # the tempfile fills to 103344 in our tests, so this is probably either
    # OS-dependent or related to timings with the RubyVM context switching.
    # To ensure our limiting works, it is enough to check that the downloaded file
    # is perceptibly smaller than the complete size of 15MB. Let's say < 1MB.
    expect(File.size(tmpfile)).to be < (1024 * 1024)
  end

  it "raises an exception if the download body limit is exceeded when using download-to-memory" do
    @session.download_byte_limit = 1024
    @session.buffer_size = 1024
    expect {
      @session.get "/very-large"
    }.to raise_error(Patron::Error)
    # On Ruby 2.x Patron::Aborted takes precedence, but
    # on 1.9 it will be Patron::PartialFileError
  end

  it "should not send the user-agent if it has been deleted from headers" do
    @session.headers.delete 'User-Agent'
    response = @session.get("/test")
    body = readback(response.body)
    expect(body.header["user-agent"]).to be_nil
  end
  
  it "should set the default User-agent" do
    response = @session.get("/test")
    body = readback(response.body)
    expect(body.header["user-agent"]).to be == [Patron.user_agent_string]
  end

  it "should include custom headers in a request" do
    response = @session.get("/test", {"User-Agent" => "PatronTest"})
    body = readback(response.body)
    expect(body.header["user-agent"]).to be == ["PatronTest"]
  end

  it "replaces a Session header with a request header that differs only in case, rather than send both" do
    @session.headers = { "User-Agent" => "session", "X-Kept" => "yes" }
    body = readback(@session.get("/test", { "user-agent" => "request" }).body)
    expect(body.header["user-agent"]).to eq(["request"])
    expect(body.header["x-kept"]).to eq(["yes"])
  end

  it "refuses a header with a CR or LF in it rather than send the header it would start" do
    expect { @session.get("/test", { "X-A" => "a\r\nX-Injected: 1" }) }.to raise_error(ArgumentError, /CR, LF or NUL/)
    @session.headers["X-Session\nX-Injected"] = "1"
    expect { @session.get("/test") }.to raise_error(ArgumentError, /CR, LF or NUL/)
  end

  describe "no_proxy" do
    around do |example|
      saved = ENV.to_h.slice("no_proxy", "NO_PROXY")
      ENV["no_proxy"] = ENV["NO_PROXY"] = "*"
      example.run
    ensure
      %w[no_proxy NO_PROXY].each { |name| saved.key?(name) ? ENV[name] = saved[name] : ENV.delete(name) }
    end

    before { @session.proxy = "http://127.0.0.1:1" }

    it "leaves libcurl to read NO_PROXY from the environment when nil" do
      expect(@session.get("/test").status).to eq(200)
    end

    it "uses the proxy for every host when empty, whatever the environment says" do
      @session.no_proxy = ""
      expect { @session.get("/test") }.to raise_error(Patron::ConnectionFailed)
    end

    it "reaches the hosts it lists without the proxy" do
      @session.no_proxy = "example.com,localhost"
      expect(@session.get("/test").status).to eq(200)
      expect { @session.request(:get, "/test", {}, no_proxy: "example.com") }.to raise_error(Patron::ConnectionFailed)
    end
  end

  it "should include default headers in a request, if they were defined" do
    @session.headers = {"User-Agent" => "PatronTest"}
    response = @session.get("/test")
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

  it "accepts the DNS cache timeout option" do
    @session.dns_cache_timeout = 60
    @session.get("/")
  end

  it "should raise an exception on timeout" do
    @session.timeout = 1
    expect {@session.get("/timeout?millis=1100")}.to raise_error(Patron::TimeoutError)
  end

  it "should raise an exception on a sub-second timeout" do
    @session.timeout = 0.3
    expect {@session.get("/timeout?millis=400")}.to raise_error(Patron::TimeoutError)
  end

  it "should raise an exception on timeout when reading from a slow resource and low speed limit is set", :timing do
    @session.timeout = 10 # Greater than the low_speed_time
    @session.low_speed_time = 2
    @session.low_speed_limit = 10

    # Our test server starts sending the body only after 5 seconds. We should be able to abort
    # by exceeding the low_speed_time.
    started = Time.now.to_f
    expect {@session.get("/slow")}.to raise_error(Patron::TimeoutError)
    delta_s = Time.now.to_f - started
    # For some reason libCURL times out after 3 seconds instead of 2 sometimes.
    expect(delta_s).to be_between(1.9, 3.5) # CI machines are slow, and libcurl sometimes needs a whole extra second
  end

  it "is able to terminate the thread that is running a slow request using Thread#kill (uses the custom unblock)", :timing do
    t = Thread.new do
      session = Patron::Session.new
      session.timeout = 10 # Greater than the sleep duration
      session.base_url = "http://localhost:#{HTTP_PORT}"
      session.get("/slow")
    end

    # Our test server starts sending the body only after 5 seconds. We should be able to abort
    # using a signal during that time.
    started = Time.now.to_f
    sleep 2 # Less than what it takes for the server to respond
    t.kill # Kill the thread forcibly
    t.join # wrap up the thread. If Patron is still busy there, this join call will still take another 1s.

    delta_s = Time.now.to_f - started
    # For some reason libCURL times out after 3 seconds instead of 2 sometimes.
    expect(delta_s).to be_between(1.9, 3.5) # CI machines are slow, and libcurl sometimes needs a whole extra second
  end

  it "is able to terminate the process that is running a slow request with SIGINT", :timing do
    pid = Process.fork do
      trap('SIGINT') do
        exit # exit the process
      end
      session = Patron::Session.new
      session.timeout = 10 # Greater than the sleep duration
      session.base_url = "http://localhost:#{HTTP_PORT}"
      session.get("/slow")
    end

    # Our test server starts sending the body only after 5 seconds. We should be able to abort
    # using a signal during that time.
    started = Time.now.to_f
    sleep 2 # Less than what it takes for the server to respond
    Process.kill("INT", pid) # Signal the process...
    Process.wait(pid) # wrap up the process. If Patron is still busy there, this call will still take another 1s.
    delta_s = Time.now.to_f - started
    # For some reason libCURL times out after 3 seconds instead of 2 sometimes.
    expect(delta_s).to be_between(1.9, 3.5) # CI machines are slow, and libcurl sometimes needs a whole extra second
  end

  it "receives progress callbacks" do
    session = Patron::Session.new
    session.timeout = 10 # # Greater than the /slow respond time (5 seconds)
    session.base_url = "http://localhost:#{HTTP_PORT}"
    callback_args = []
    session.progress_callback = Proc.new {|dltotal, dlnow, ultotal, ulnow|
      callback_args << [dltotal, dlnow, ultotal, ulnow]
    }
    session.get("/slow")
    expect(callback_args).not_to be_empty

    # Make sure that the callback setting was not reset.
    callback_args = []
    session.get("/slow")
    expect(callback_args).not_to be_empty
  end

  it "should follow redirects by default" do
    @session.max_redirects = 1
    response = @session.get("/redirect")
    body = readback(response.body)
    expect(response.status).to be == 200
    expect(body.path).to be == "/test"
  end

  it "should not keep the Location header from the redirecting response" do
    @session.max_redirects = 1
    response = @session.get("/redirect")
    expect(response.headers.keys.map(&:downcase)).not_to include('location')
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
  
  it "should call to_s on the data being uploaded via GET if it is not already a String" do
    data = 12345
    response = @session.request(:get, "/test", {}, :data => data)
    body = readback(response.body)
    expect(body.request_method).to be == "GET"
  end
  
  it "should upload data with :get" do
    # Sending a request body with a GET request is a technique seldom used,
    # but it does get used nevertheless - for instance, it is a usual
    # practice when interacting with an ElasticSearch cluster where
    # you can have very deeply going queries, which are still technically GETs
    data = Random.new.bytes(1024 * 24)
    response = @session.request(:get, "/test", {}, :data => data)
    body = readback(response.body)
    expect(body.request_method).to be == "GET"
    expect(body.header['content-length']).to be == [data.size.to_s]
  end
  
  it "should upload data with :put" do
    data = Random.new.bytes(1024 * 24)
    response = @session.put("/test", data)
    body = readback(response.body)
    expect(body.request_method).to be == "PUT"
    expect(body.header['content-length']).to be == [data.size.to_s]
  end

  it "should upload a Tempfile with :put" do
    data = Tempfile.new 'data-buffer'
    data << Random.new.bytes(1024 * 64)
    data.flush; data.rewind
    
    response = @session.put("/test", data, {'Expect' => ''})
    body = readback(response.body)
    expect(body.request_method).to be == "PUT"
    expect(body.header['content-length']).to be == [data.size.to_s]
  end
  
  it "should upload data with :patch" do
    data = "upload data"
    response = @session.patch("/testpatch", data)
    body = readback(response.body)
    expect(body.body).to eq("upload data")
  end

  it "should upload data with :delete" do
    data = "upload data"
    response = @session.request(:delete, "/test", {}, :data => data)
    body = readback(response.body)
    expect(body.request_method).to be == "DELETE"
    expect(body.header['content-length']).to be == [data.size.to_s]
  end

  describe "verbs without a method of their own" do
    it "sends OPTIONS, QUERY and WebDAV verbs with a body, and without one" do
      %w[OPTIONS QUERY PROPFIND MKCOL].each do |verb|
        sent = readback(@session.request(verb.downcase, "/test", { "Content-Type" => "text/plain" }, data: "the body").body)
        expect([sent.request_method, sent.body]).to eq([verb, "the body"])

        sent = readback(@session.request(verb, "/test").body)
        expect([sent.request_method, sent.body]).to eq([verb, ""])
      end
    end

    it "sends a form-encoded Hash, a file and an IO as the body of a custom verb" do
      sent = readback(@session.request(:query, "/test", {}, data: { q: "a b" }).body)
      expect(sent.body).to eq("q=a%20b")

      Tempfile.create("query") do |file|
        file.write("from a file")
        file.flush
        sent = readback(@session.request(:query, "/test", {}, file: file.path).body)
        expect(sent.body).to eq("from a file")
      end

      sent = readback(@session.request(:propfind, "/test", {}, data: StringIO.new("<propfind/>")).body)
      expect([sent.request_method, sent.body]).to eq(["PROPFIND", "<propfind/>"])
    end

    it "sends TRACE without a body" do
      sent = readback(@session.request(:trace, "/test").body)
      expect([sent.request_method, sent.body]).to eq(["TRACE", ""])
    end

    it "sends params in the URL along with a form-encoded body, as RFC 10008 has QUERY take both" do
      sent = readback(@session.request(:query, "/test?a=1", {}, query: { b: "x y" }, data: { q: "a&b" }).body)
      expect(sent.fullpath).to eq("/test?a=1&b=x%20y")
      expect(sent.header["content-type"]).to eq(["application/x-www-form-urlencoded"])
      expect(sent.body).to eq("q=a%26b")
    end

    it "keeps the verb and the body of anything but POST through a 301 and a 302, and of everything through a 307 and a 308" do
      @session.max_redirects = 1
      %w[301 302 307 308].each do |status|
        %i[query put delete].each do |verb|
          sent = readback(@session.request(verb, "/redirect-to?status=#{status}&url=/test", {}, data: "the body").body)
          expect([status, sent.request_method, sent.body]).to eq([status, verb.to_s.upcase, "the body"])
        end
      end
      %w[307 308].each do |status|
        sent = readback(@session.post("/redirect-to?status=#{status}&url=/test", "the body").body)
        expect([status, sent.request_method, sent.body]).to eq([status, "POST", "the body"])
      end
    end

    it "turns a POST after a 301, a 302 or a 303, and anything after a 303, into a GET", if: (Patron.libcurl_version_exact <=> [8, 13, 0]) >= 0 do
      @session.max_redirects = 1
      %w[301 302 303].each do |status|
        sent = readback(@session.post("/redirect-to?status=#{status}&url=/test", "the body").body)
        expect([status, sent.request_method, sent.body]).to eq([status, "GET", ""])
      end
      %i[query put delete].each do |verb|
        sent = readback(@session.request(verb, "/redirect-to?status=303&url=/test", {}, data: "the body").body)
        expect([verb, sent.request_method, sent.body]).to eq([verb, "GET", ""])
      end
    end

    it "refuses a body with HEAD or TRACE, rather than drop it" do
      expect { @session.request(:trace, "/test", {}, data: "x") }.to raise_error(ArgumentError, /TRACE request can not have a body/)
      expect { @session.request(:head, "/test", {}, data: "x") }.to raise_error(ArgumentError, /HEAD request can not have a body/)
      expect { @session.request(:head, "/test", {}, file: __FILE__) }.to raise_error(ArgumentError, /HEAD/)
    end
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
    captured = capture_request do |url|
      session = Patron::Session.new
      session.base_url = url
      session.timeout = 5
      session.put_file("/test", "LICENSE")
    end
    expect(captured.request_line).to start_with("PUT ")
    expect(captured.headers["transfer-encoding"]).to be == "chunked"
    expect(captured.headers).to_not have_key("content-length")
    expect(captured.body.bytesize).to be == File.size("LICENSE")
  end
  
  it "should call to_s on the data being uploaded via POST if it is not already a String" do
    data = 12345
    response = @session.post("/testpost", data)
    body = readback(response.body)
    expect(body['body']).to eq("12345")
  end
  
  it "should upload data with :post" do
    data = "upload data"
    response = @session.post("/test", data)
    body = readback(response.body)
    expect(body.request_method).to be == "POST"
    expect(body.header['content-length']).to be == [data.size.to_s]
  end

  it "should POST a hash of arguments as a urlencoded form" do
    data = {:foo => 123, 'baz' => '++hello world++'}
    response = @session.post("/testpost", data)
    body = readback(response.body)
    expect(body['content_type']).to be == "application/x-www-form-urlencoded"
    expect(body['body']).to match(/baz=%2B%2Bhello%20world%2B%2B/)
    expect(body['body']).to match(/foo=123/)
  end

  it "sends a nested Hash body the same way through #post and the :data option" do
    data = { user: { name: "Tom & Jerry", tags: ["a", "b c"] } }
    expected = "user%5Bname%5D=Tom%20%26%20Jerry&user%5Btags%5D%5B%5D=a&user%5Btags%5D%5B%5D=b%20c"
    expect(readback(@session.post("/testpost", data).body).body).to eq(expected)
    expect(readback(@session.request(:put, "/test", {}, data: data).body).body).to eq(expected)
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
    captured = capture_request do |url|
      session = Patron::Session.new
      session.base_url = url
      session.timeout = 5
      session.post_file("/test", "LICENSE")
    end
    expect(captured.request_line).to start_with("POST ")
    expect(captured.headers["transfer-encoding"]).to be == "chunked"
    expect(captured.headers).to_not have_key("content-length")
    expect(captured.body.bytesize).to be == File.size("LICENSE")
  end

  context "with a request body that responds to #read" do
    def chunked_pipe(*chunks)
      reader, writer = IO.pipe
      Thread.new do
        chunks.each { |chunk| writer.write(chunk); sleep 0.01 }
        writer.close
      end
      reader
    end

    def read_once(str)
      readable = Object.new
      readable.define_singleton_method(:read) do |_len, _buf = nil|
        chunk, str = str, nil
        chunk
      end
      readable
    end

    it "streams a StringIO with :put" do
      data = Random.new.bytes(1024 * 200)
      body = readback(@session.put("/test", StringIO.new(data)).body)
      expect(body.request_method).to eq("PUT")
      expect(body.header['content-length']).to eq([data.bytesize.to_s])
      expect(body.body).to eq(data)
    end

    it "streams a StringIO with :post" do
      response = @session.post("/test", StringIO.new("streamed post body"))
      body = readback(response.body)
      expect(body.request_method).to eq("POST")
      expect(body.header['content-length']).to eq(["18"])
      expect(body.body).to eq("streamed post body")
    end

    it "sends a StringIO as its contents, not its inspect" do
      body = readback(@session.patch("/test", StringIO.new("patched")).body)
      expect(body.request_method).to eq("PATCH")
      expect(body.body).to eq("patched")
    end

    it "sends what is left of a StringIO that was partially read" do
      io = StringIO.new("hello world")
      io.read(6)
      body = readback(@session.put("/test", io).body)
      expect(body.header['content-length']).to eq(["5"])
      expect(body.body).to eq("world")
    end

    it "streams a body with :delete and with :get" do
      %i[delete get].each do |verb|
        body = readback(@session.request(verb, "/test", {}, data: StringIO.new("with #{verb}")).body)
        expect(body.request_method).to eq(verb.to_s.upcase)
        expect(body.body).to eq("with #{verb}")
      end
    end

    it "streams an IO.pipe written to in several chunks" do
      body = readback(@session.put("/test", chunked_pipe("one ", "two ", "three")).body)
      expect(body.request_method).to eq("PUT")
      expect(body.body).to eq("one two three")
    end

    it "uses chunked transfer-encoding for a readable without a size" do
      # Puma decodes the chunked framing, so look at the raw request instead
      captured = capture_request do |url|
        Patron::Session.new(base_url: url, timeout: 5).put("/test", chunked_pipe("one ", "two ", "three"))
      end
      expect(captured.request_line).to start_with("PUT ")
      expect(captured.headers["transfer-encoding"]).to eq("chunked")
      expect(captured.headers).not_to have_key("content-length")
      expect(captured.body).to eq("one two three")
    end

    it "takes the size from a Content-Length header when the readable has no #size" do
      captured = capture_request do |url|
        Patron::Session.new(base_url: url, timeout: 5).put("/test", read_once("sized"), {'Content-Length' => '5'})
      end
      expect(captured.headers["content-length"]).to eq("5")
      expect(captured.headers).not_to have_key("transfer-encoding")
      expect(captured.body).to eq("sized")
    end

    it "sends what the writer has written so far, rather than waiting for a full buffer" do
      # Each word gets time to leave the pipe before the next one is written. A #read(64KB) would
      # only return at EOF and send everything as one chunk
      reader, writer = IO.pipe
      Thread.new do
        %w[one two three].each { |word| writer.write(word); sleep 0.1 }
        writer.close
      end
      captured = capture_request do |url|
        Patron::Session.new(base_url: url, timeout: 10).put("/test", reader)
      end
      expect(captured.body).to eq("onetwothree")
      expect(captured.chunk_sizes).to eq([3, 3, 5])
    end

    it "prefers #readpartial over #read and takes its EOFError for the end of the body" do
      source = StringIO.new("abcdefghij")
      readable = Object.new
      readable.define_singleton_method(:read) { |*| raise "#read should not be called" }
      readable.define_singleton_method(:readpartial) { |_len, buf = nil| source.readpartial(3, buf) }
      body = readback(@session.put("/test", readable).body)
      expect(body.body).to eq("abcdefghij")
    end

    it "lets an exception from #read propagate and keeps the Session usable" do
      failing = Object.new
      def failing.read(*) = raise(EOFError, "the source went away")
      expect { @session.put("/test", failing) }.to raise_error(EOFError, "the source went away")
      expect(@session.get("/test").status).to eq(200)
    end

    it "raises a Patron::Error when #read returns more than was asked for" do
      greedy = Object.new
      def greedy.read(len, _buf = nil) = "x" * (len + 1)
      expect { @session.put("/test", greedy) }.to raise_error(Patron::Error) { |e|
        expect(e.curl_code).to eq(26) # CURLE_READ_ERROR
      }
      expect(@session.get("/test").status).to eq(200)
    end

    it "rewinds a seekable readable to send the body again after a 307" do
      response = @session.put("/redirect-307", StringIO.new("sent twice"))
      expect(response.url).to end_with("/test")
      body = readback(response.body)
      expect(body.request_method).to eq("PUT")
      expect(body.body).to eq("sent twice")
    end

    it "fails cleanly on a 307 when the readable cannot be rewound" do
      @session.timeout = 5
      reader, writer = IO.pipe
      writer.write("only once")
      writer.close
      [reader, read_once("only once")].each do |readable|
        expect { @session.put("/redirect-307", readable) }.to raise_error(Patron::Error) { |e|
          expect(e.curl_code).to eq(65) # CURLE_SEND_FAIL_REWIND
        }
      end
      expect(@session.get("/test").status).to eq(200)
    end
  end

  it "sends the file again after a 307 with :put_file and :post_file" do
    %i[put_file post_file].each do |method|
      response = @session.public_send(method, "/redirect-307", "LICENSE")
      expect(response.url).to end_with("/test")
      body = readback(response.body)
      expect(body.request_method).to eq(method.to_s.split("_").first.upcase)
      expect(body.body).to eq(File.read("LICENSE"))
    end
  end

  it "should pass credentials as http basic auth" do
    @session.username = "foo"
    @session.password = "bar"
    response = @session.get("/test")
    body = readback(response.body)
    expect(body.header['authorization']).to be == [encode_authz("foo", "bar")]
  end

  it "should store cookies across multiple requests" do
    tf = Tempfile.new('cookiejar')
    tf.close
    cookie_jar_path = tf.path
    
    @session.handle_cookies(cookie_jar_path)
    response = @session.get("/setcookie").body
    
    cookie_jar_contents = tf.open.read
    tf.unlink
    expect(cookie_jar_contents).not_to be_empty
    expect(cookie_jar_contents).to include('Netscape HTTP Cookie File')
  end
  
  it "should handle cookies if set" do
    @session.handle_cookies
    response = @session.get("/setcookie").body
    expect(readback(response).header['cookie'].first).to be == "session_id=foo123"
  end

  it "keeps cookies across requests on the same Session, not just across redirects" do
    @session.handle_cookies
    @session.get("/setcookie")
    response = @session.get("/test").body
    expect(readback(response).header['cookie']).to eq(["session_id=foo123"])
  end

  it "should not handle cookies by default" do
    response = @session.get("/setcookie").body
    expect(readback(response).header).to_not include('cookie')
  end

  it "should ignore a wrong Content-Length when asked to" do
    expect {
      @session.ignore_content_length = true
      @session.get("/wrongcontentlength", { 'Connection' => 'close' })
    }.to_not raise_error
  end

  it "should fail by default with a Content-Length too high" do
    expect {
      @session.ignore_content_length = nil
      @session.get("/wrongcontentlength", { 'Connection' => 'close' })
    }.to raise_error(Patron::PartialFileError)
  end

  it "should raise exception if cookie store is not writable or readable" do
    expect { @session.handle_cookies("/trash/clash/foo") }.to raise_error(ArgumentError)
  end

  it "should work with multiple threads" do
    threads = []
    3.times do
      threads << Thread.new do
        session = Patron::Session.new
        session.base_url = "http://localhost:#{HTTP_PORT}"
        session.post_file("/test", "LICENSE")
      end
    end
    threads.each {|t| t.join }
  end

  it "should limit the buffer_size" do
    # Buffer size is tricky to test, as it only affects the buffer size for each
    # read and it's not really visible at this, higher level. It's also only a
    # suggestion rather than a command so it may not even take affect. Currently
    # we just test that the response completes without any issues, it would be nice
    # to have a more robust test here.
    @session.buffer_size = 1

    body = nil

    expect {
      response = @session.get("/test")
      body = readback(response.body)
    }.to_not raise_error

    expect(body.request_method).to be == "GET"
  end

  it "should automatically decompress using Content-Encoding if requested" do
    @session.automatic_content_encoding = true
    response = @session.get('/deflate-compressed')
    
    expect(response.headers['content-length']).to eq('125')
    
    body = response.body
    expect(body).to match(/Some highly compressible data/)
    expect(body.bytesize).to eq(29696)
  end
  
  it "should serialize query params and append them to the url" do
    response = @session.request(:get, "/test", {}, :query => {:foo => "bar"})
    request = readback(response.body)
    expect(request.path + '?' + request.query_string).to be == "/test?foo=bar"
  end

  it "should escape the values of a Hash in the :query option" do
    response = @session.request(:get, "/test", {}, :query => {:q => "a&b=c+d", :rate => "100%"})
    request = readback(response.body)
    expect(request.query_string).to be == "q=a%26b%3Dc%2Bd&rate=100%25"
  end

  it "should nest Arrays and Hashes in the :query option" do
    response = @session.request(:get, "/test", {}, :query => {:ids => [1, 2], :f => {:a => "x"}, :none => []})
    request = readback(response.body)
    expect(request.query_string).to be == "ids%5B%5D=1&ids%5B%5D=2&f%5Ba%5D=x"
  end

  it "should merge parameters in the :query option with pre-existing query parameters" do
    response = @session.request(:get, "/test?foo=bar", {}, :query => {:baz => "quux"})
    request = readback(response.body)
    expect(request.path + '?' + request.query_string).to be == "/test?foo=bar&baz=quux"
  end

  def encode_authz(user, passwd)
    "Basic " + ["#{user}:#{passwd}"].pack("m0")
  end

  describe 'when using a subclass with a custom Response' do
    
    class CustomResponse
      attr_reader :constructor_args
      def initialize(**constructor_args)
        @constructor_args = constructor_args
      end
    end
    
    class CustomizedSession < Patron::Session
      def response_class
        CustomResponse
      end
    end
    
    it 'instantiates the customized response object' do
      @session = CustomizedSession.new
      @session.base_url = "http://localhost:#{HTTP_PORT}"
      response = @session.request(:get, "/test", {}, :query => {:foo => "bar"})
      
      expect(response).to be_kind_of(CustomResponse)
      expect(response.constructor_args.keys).to include(:url, :status, :redirect_count, :header_data, :body, :default_charset, :timings)
    end
  end
  
  describe 'when instantiating with hash arguments' do

    let(:args) { {
        :timeout => 10,
        :dns_cache_timeout => 10,
        :base_url => "http://localhost:#{HTTP_PORT}",
        :headers => {'User-Agent' => 'myapp/1.0'}
    } }

    let(:session) { Patron::Session.new(**args) }

    it 'sets the base_url' do
      expect(session.base_url).to be == args[:base_url]
    end

    it 'sets timeout' do
      expect(session.timeout).to be == args[:timeout]
    end

    it 'sets DNS cache timeout' do
      expect(session.dns_cache_timeout).to be == args[:dns_cache_timeout]
    end

    it 'sets headers' do
      expect(session.headers).to be == args[:headers]
    end

    context 'when given an incorrect accessor name' do
      let(:args) { { :not_a_real_accessor => "http://localhost:#{HTTP_PORT}" }}
      it 'raises no method error' do
        expect { session }.to raise_error NoMethodError
      end
    end

  end

  describe 'when instantiating with a block' do
    args = {
        :timeout => 10,
        :base_url => "http://localhost:#{HTTP_PORT}",
        :headers => {'User-Agent' => 'myapp/1.0'}
    }

    session = Patron::Session.new do |patron|
      patron.timeout = args[:timeout]
      patron.base_url = args[:base_url]
      patron.headers = args[:headers]
    end

    it 'sets the base_url' do
      expect(session.base_url).to be == args[:base_url]
    end

    it 'sets timeout' do
      expect(session.timeout).to be == args[:timeout]
    end

    it 'sets headers' do
      expect(session.headers).to be == args[:headers]
    end

    context 'when given an incorrect accessor name' do
      it 'raises no method error' do
        expect {
          Patron::Session.new do |patron|
            patron.timeoutttt = args[:timeout]
          end
        }.to raise_error NoMethodError
      end
    end
  end

  # ------------------------------------------------------------------------
  describe 'when debug is enabled' do
    it 'it should not clobber stderr' do
      rdev = STDERR.stat.rdev

      retval = @session.enable_debug
      expect(retval).to eq(@session)
      expect(STDERR.stat.rdev).to be == rdev

      retval = @session.enable_debug
      expect(retval).to eq(@session)
      expect(STDERR.stat.rdev).to be == rdev
    end
  end

  # ------------------------------------------------------------------------
  # Regression specs for the memory-safety fixes that first shipped on the 0.13 line (#207)
  describe 'memory-safety regressions from 0.13' do
    it "unescapes a %00 to a NUL byte instead of cutting the string there" do
      expect(@session.unescape("a%00b").b).to be == "a\0b".b
      expect(@session.escape("a\0b")).to be == "a%00b"
    end

    it "rejects a file path with an embedded NUL byte" do
      expect { @session.enable_debug("/tmp/x\0y") }.to raise_error(ArgumentError)
      expect { @session.handle_cookies("/tmp/x\0y") }.to raise_error(ArgumentError)
    end

    it "accepts a download body limit above 2 GiB and timeouts given as Floats" do
      @session.download_byte_limit = 5 * 1024 * 1024 * 1024
      @session.dns_cache_timeout = 2.5
      @session.low_speed_time = 2.5
      @session.low_speed_limit = 1.5
      expect(@session.get("/test").status).to be == 200
    end

    it "can be interrupted with Timeout.timeout while a progress callback is set", :timing do
      @session.timeout = 10
      @session.progress_callback = Proc.new { |*| }

      started = Time.now.to_f
      expect { Timeout.timeout(1) { @session.get("/slow") } }.to raise_error(Timeout::Error)
      expect(Time.now.to_f - started).to be < 3

      @session.progress_callback = nil
      expect(@session.get("/test").status).to be == 200
    end

    it "raises the right exception class after the heap has been compacted" do
      # The exception classes are looked up from C once at load time; if they
      # were not registered with the GC, compaction would move them away
      skip "no compaction on this Ruby" unless GC.respond_to?(:verify_compaction_references)
      begin
        GC.verify_compaction_references(expand_heap: true, toward: :empty)
      rescue NotImplementedError
        skip "compaction is not supported on this platform"
      end

      expect { @session.get("http://localhost:1/") }.to raise_error(Patron::ConnectionFailed)
    end

    it "keeps a request body built by #to_s alive for the duration of the transfer" do
      # The body only exists as the return value of #to_s - GC.stress makes the window reliable
      payload = Random.new.bytes(64 * 1024)
      body_object = Object.new
      body_object.define_singleton_method(:to_s) { payload + '' }

      begin
        GC.stress = true
        [:post, :put, :delete].each do |verb|
          response = @session.request(verb, "/test", {}, data: body_object)
          body = readback(response.body)
          expect(body.request_method).to be == verb.to_s.upcase
          expect(body.body.b).to be == payload
        end
      ensure
        GC.stress = false
      end
    end

    it "sends multipart field names and binary values intact" do
      # A Symbol key gets stringified into a temporary libcurl must copy,
      # and a value with NUL bytes must survive past the first one
      value = "before\0middle\0after".b
      response = @session.post_multipart("/test", { :sym_key => value }, { :test_file => "LICENSE" })
      raw = readback(response.body).body.b
      expect(raw).to include('name="sym_key"')
      expect(raw).to include(value)
      expect(raw).to include('name="test_file"; filename="LICENSE"')
      expect(raw).to include(File.read("LICENSE").b)
    end

    it "sends a large multipart field as it was when the request started, through compaction" do
      value = Random.new(7).bytes(3 * 1024 * 1024)
      original = value.dup
      @session.progress_callback = proc do |_, _, _, ulnow|
        # The field is read from the caller's bytes while it is sent: changing them must not show,
        # and compaction must not leave libcurl reading from where the String used to be
        if ulnow > 0 && !value.frozen?
          value.replace("changed")
          value.freeze
          GC.compact
        end
      end
      raw = readback(@session.post_multipart("/test", { big: value }, {}).body).body.b
      expect(value).to eq("changed")
      expect(raw).to include(original)
    ensure
      @session.progress_callback = nil
    end

    it "sends a multipart field again after a 307" do
      @session.max_redirects = 1
      raw = readback(@session.post_multipart("/redirect-to?status=307&url=/test", { field: "the value" }, {}).body).body
      expect(raw).to include('name="field"')
      expect(raw).to include("the value")
    end

    it "refuses to run two requests on one Session from two threads at the same time" do
      @session.timeout = 10

      outcomes = Array.new(2) do
        Thread.new do
          begin
            @session.get("/slow")
            :completed
          rescue Patron::Error => e
            e
          end
        end
      end.map(&:value)

      refused = outcomes.grep(Patron::Error)
      expect(refused.size).to be == 1
      expect(refused.first.message).to include("another thread")
      expect(outcomes - refused).to be == [:completed]

      # ...and is free again once the in-flight request is done
      expect(@session.get("/test").status).to be == 200
    end
  end
end
