# frozen_string_literal: true

require 'socket'

describe Patron::Session, "#connect_to", :session do
  # Neither of these two resolves (RFC 6761), and nobody answers on the address (RFC 5737)
  let(:pinned) { "http://images.invalid:#{HTTP_PORT}/test" }
  let(:nowhere) { "192.0.2.1" }

  before { @session = Patron::Session.new(connect_timeout: 0.5) }

  it "connects to the given address, and keeps the name for the Host header" do
    @session.connect_to = { "images.invalid:#{HTTP_PORT}" => "127.0.0.1" }
    response = @session.get(pinned)
    expect(readback(response.body).header["host"]).to eq(["images.invalid:#{HTTP_PORT}"])
    expect(response.url).to eq(pinned)
  end

  it "only applies to the request it is given to" do
    pin = { "images.invalid:#{HTTP_PORT}" => "127.0.0.1" }
    expect(@session.request(:get, pinned, {}, connect_to: pin).status).to eq(200)
    expect { @session.get(pinned) }.to raise_error(Patron::HostResolutionError)
  end

  it "does not reuse a connection which goes elsewhere" do
    url = "http://localhost:#{HTTP_PORT}/test"
    expect(@session.get(url).status).to eq(200)
    expect { @session.request(:get, url, {}, connect_to: { "localhost:#{HTTP_PORT}" => nowhere }) }.to raise_error(Patron::Error)
    expect(@session.get(url).status).to eq(200)
  end

  it "finds the host whatever its case, and with or without the dot at the end" do
    ["IMAGES.invalid", "images.invalid."].each do |host|
      expect(@session.request(:get, pinned, {}, connect_to: { "#{host}:#{HTTP_PORT}" => "127.0.0.1" }).status).to eq(200)
      url = "http://#{host}:#{HTTP_PORT}/test"
      expect(@session.request(:get, url, {}, connect_to: { "images.invalid:#{HTTP_PORT}" => "127.0.0.1" }).status).to eq(200)
    end
  end

  it "looks up the hosts it does not list" do
    @session.connect_to = { "localhost:1" => nowhere, "other.invalid:#{HTTP_PORT}" => "127.0.0.1" }
    expect(@session.get("http://localhost:#{HTTP_PORT}/test").status).to eq(200)
    expect { @session.get(pinned) }.to raise_error(Patron::HostResolutionError)
  end

  it "takes IPv6 addresses" do
    server = begin
      TCPServer.new("::1", 0)
    rescue SystemCallError
      skip "no IPv6 here"
    end
    answering = Thread.new do
      client = server.accept
      nil while (line = client.gets) && line != "\r\n"
      client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nv6")
      client.close
    end
    port = server.addr[1]
    @session.connect_to = { "images.invalid:#{port}" => "::1" }
    expect(@session.get("http://images.invalid:#{port}/").body).to eq("v6")
  ensure
    server&.close
    answering&.join(2)
  end

  it "checks the certificate against the name in the URL, not the address" do
    @session.connect_timeout = 10
    @session.cert_bundle_path = File.join(__dir__, 'support', 'certs', 'cacert.pem')
    @session.connect_to = { "localhost:#{HTTPS_PORT}" => "127.0.0.1", "images.invalid:#{HTTPS_PORT}" => "127.0.0.1" }
    expect(@session.get("https://localhost:#{HTTPS_PORT}/test").status).to eq(200)
    expect { @session.get("https://images.invalid:#{HTTPS_PORT}/test") }.to raise_error(Patron::Error) { |e| expect(e.curl_code).to eq(60) }
  end

  it "has a proxy connect to the address as well" do
    with_connect_proxy do |proxy|
      @session.proxy = proxy
      @session.no_proxy = ""
      @session.connect_to = { "images.invalid:#{HTTP_PORT}" => "127.0.0.1" }
      expect(@session.get(pinned).status).to eq(200)
    end
  end

  it "gives a request its own, nil included" do
    @session.connect_to = { "images.invalid:#{HTTP_PORT}" => "127.0.0.1" }
    expect { @session.request(:get, pinned, {}, connect_to: nil) }.to raise_error(Patron::HostResolutionError)
  end

  # libcurl would ignore these, and do the lookup we wanted to avoid
  it "refuses what libcurl would not understand" do
    [{ "example.com" => "127.0.0.1" }, { "example.com:https" => "127.0.0.1" }, { ":443" => "127.0.0.1" },
     { "https://example.com:443" => "127.0.0.1" }, { "example.com:443" => "localhost" }, { "example.com:443" => nil },
     { "example.com:443" => "127.0.0.1:80" }, { "example.com:443" => "10.0.0.0/8" }, { "example.com:443" => "" },
     "example.com:443:127.0.0.1", ["example.com:443"]].each do |wrong|
      expect { @session.connect_to = wrong }.to raise_error(ArgumentError, /connect_to/), wrong.inspect
      expect { Patron::Request.new(connect_to: wrong) }.to raise_error(ArgumentError, /connect_to/), wrong.inspect
    end
  end

  it "survives Marshal and comparison" do
    request = Patron::Request.new(url: pinned, connect_to: { "[::1]:80" => "::1", "example.com:443" => "127.0.0.1" })
    expect(Marshal.load(Marshal.dump(request))).to eq(request)
    expect(request.connect_to_entries).to eq(["[::1]:80:[::1]:", "example.com:443:127.0.0.1:", "example.com.:443:127.0.0.1:"])
  end
end
