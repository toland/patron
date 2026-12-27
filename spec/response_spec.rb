# frozen_string_literal: true


## -------------------------------------------------------------------
##
## Copyright (c) 2009 Phillip Toland <phil.toland@gmail.com>
##
## Permission is hereby granted, free of charge, to any person obtaining a copy
## of this software and associated documentation files (the "Software"), to deal
## in the Software without restriction, including without limitation the rights
## to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
## copies of the Software, and to permit persons to whom the Software is
## furnished to do so, subject to the following conditions:
##
## The above copyright notice and this permission notice shall be included in
## all copies or substantial portions of the Software.
##
## THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
## IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
## FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
## AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
## LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
## OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
## THE SOFTWARE.
##
## -------------------------------------------------------------------
require 'fileutils'

describe Patron::Response, :session do
  around(:each) do |example|
    previous_internal = Encoding.default_internal
    example.run
    Encoding.default_internal = previous_internal
  end
  
  before(:each) do
    @session = Patron::Session.new
    @session.base_url = "http://localhost:#{HTTP_PORT}"
  end

  it 'recovers the status code' do
    response = @session.get("/repetitiveheader")
    expect(response.status).to be_kind_of(Integer)
    expect(response.status).to eq(200)
  end
  
  it 'saves the definitive URL in the url attribute' do
    headers = "HTTP/1.1 200 OK \r\nContent-Type: text/plain\r\n"
    response = Patron::Response.new(url: "http://example.com/url", status: 200, redirect_count: 0, header_data: headers, body: "", default_charset: "UTF-8")
    expect(response.url).to eq("http://example.com/url")
  end
  
  it 'parses the status code and supports ok? and error?' do
    headers = "HTTP/1.1 200 OK \r\nContent-Type: text/plain\r\n"
    body = "abc"
    response = Patron::Response.new(url: "url", status: 200, redirect_count: 0, header_data: headers, body: body, default_charset: "UTF-8")
    expect(response.status).to eq(200)
    expect(response).to be_ok
    expect(response).not_to be_error
    
    headers = "HTTP/1.1 400 Bad Request \r\nContent-Type: text/plain\r\n"
    body = "abc"
    response = Patron::Response.new(url: "url", status: 400, redirect_count: 0, header_data: headers, body: body, default_charset: "UTF-8")
    expect(response.status).to eq(400)
    expect(response).not_to be_ok
    expect(response).to be_error
  end
  
  it "pulls out content_length and the media type of content_type" do
    headers = "HTTP/1.1 200 OK\r\ncontent-type: Text/HTML; charset=utf-8\r\nContent-Length: 42\r\n"
    response = Patron::Response.new(url: "url", status: 200, header_data: headers, body: "")
    expect(response.content_length).to eq(42)
    expect(response.sized?).to be(true)
    expect(response.content_type).to eq("text/html")

    response = Patron::Response.new(url: "url", status: 200, header_data: "HTTP/1.1 200 OK\r\nContent-Length: lots\r\n", body: "")
    expect(response.content_length).to be_nil
    expect(response.sized?).to be(false)
    expect(response.content_type).to be_nil
  end

  it "is not sized? when the response is chunked, since there is no Content-Length then" do
    headers = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n"
    response = Patron::Response.new(url: "url", status: 200, header_data: headers, body: "abc")
    expect(response.content_length).to be_nil
    expect(response.sized?).to be(false)
  end

  it "looks headers up regardless of the case the server used" do
    headers = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nx-powered-by: hamsters\r\n"
    response = Patron::Response.new(url: "url", status: 200, header_data: headers, body: "")
    expect(response.headers).to be_a(Patron::Headers)
    expect(response.headers["content-type"]).to eq("text/plain")
    expect(response.headers["X-Powered-By"]).to eq("hamsters")
    expect(response.headers).to have_key("CONTENT-TYPE")
    expect(response.headers.fetch("x-POWERED-by")).to eq("hamsters")
    expect(response.headers.keys).to eq(["Content-Type", "x-powered-by"]) # as they came in
  end

  it "should strip extra spaces from header values" do
    response = @session.get("/test")
    # All digits, no spaces
    expect(response.headers['content-length']).to match(/^\d+$/)
  end

  it "should return an array of values when multiple header fields have same name" do
    response = @session.get("/repetitiveheader")
    expect(response.headers['set-cookie']).to be == ["a=1","b=2"]
  end
  
  describe '#decoded_body and #inspectable_body' do
    it "should raise with explicitly binary response bodies but allow an inspectable body" do
      Encoding.default_internal = Encoding::UTF_8
      response = @session.get("/picture")
      expect(response.headers['content-type']).to be == 'image/png'
      expect(response.body.encoding).to be == Encoding::BINARY
      expect(response).not_to be_body_decodable
      expect {
        response.decoded_body
      }.to raise_error(Patron::NonRepresentableBody)
      
      inspectable = response.inspectable_body
      expect(inspectable.encoding).to eq(Encoding::UTF_8)
      expect(inspectable).to be_valid_encoding
    end
    
    it "should encode body in the internal charset" do
      allow(Encoding).to receive(:default_internal).and_return("UTF-8")

      greek_encoding = Encoding.find("ISO-8859-7")
      utf_encoding = Encoding.find("UTF-8")

      headers = "HTTP/1.1 200 OK \r\nContent-Type: text/css;charset=ISO-8859-7\r\n"
      body = "Ππ".encode(greek_encoding) # Greek alphabet

      response = Patron::Response.new(url: "url", status: "status", redirect_count: 0, header_data: headers, body: body, default_charset: nil)

      expect(response).to be_body_decodable
      expect(response.decoded_body.encoding).to eql(utf_encoding)
    end

    it "should pick up the charset from a lowercase content-type header" do
      allow(Encoding).to receive(:default_internal).and_return("UTF-8")

      headers = "HTTP/2 200\r\ncontent-type: text/css;charset=ISO-8859-7\r\n"
      body = "Ππ".encode(Encoding::ISO_8859_7)

      response = Patron::Response.new(url: "url", status: 200, redirect_count: 0, header_data: headers, body: body, default_charset: nil)

      expect(response.charset).to eq("ISO-8859-7")
      expect(response.decoded_body).to eq("Ππ")
    end
    
    it "should fallback to default charset when header or body charset is not valid" do
      allow(Encoding).to receive(:default_internal).and_return("UTF-8")

      encoding = Encoding.find("UTF-8")
      headers = "HTTP/1.1 200 OK \r\nContent-Type: text/css; charset=invalid\r\n"
      body = +"who knows which encoding this CSS is in?"

      response = Patron::Response.new(url: "url", status: "status", redirect_count: 0, header_data: headers, body: body, default_charset: "UTF-8")
      expect(response.charset).to eq('invalid')
      
      expect(response).not_to be_body_decodable
      expect {
        response.decoded_body
      }.to raise_error(Patron::HeaderCharsetInvalid)
    end

    it "refuses a charset that Encoding.find finds nil for" do
      Encoding.default_internal = nil # Encoding.find("internal") is nil then
      headers = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=internal\r\n"
      response = Patron::Response.new(url: "url", status: 200, header_data: headers, body: +"hi")

      expect(response).not_to be_body_decodable
      expect { response.decoded_body }.to raise_error(Patron::HeaderCharsetInvalid)
    end
  end

  it "decodes a header that contains UTF-8 even though internal encoding is ASCII" do
    Encoding.default_internal = Encoding::ASCII
    encoding = Encoding.find("UTF-8")
    headers = "HTTP/1.1 200 OK \r\nContent-Disposition: attachment,filename=\"žфайлец.txt\"\r\n"
    body = +"this is a file with a Russian filename set in content-disposition"

    response = Patron::Response.new(url: "url", status: "status", redirect_count: 0, header_data: headers, body: body, default_charset: "UTF-8")
    dispo = response.headers['Content-Disposition']
    expect(dispo.encoding).to eq(Encoding::UTF_8)
  end
  
  it "should be able to serialize and deserialize itself" do
    expect(Marshal.load(Marshal.dump(@request))).to eql(@request)
  end
end
