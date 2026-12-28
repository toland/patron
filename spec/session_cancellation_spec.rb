# frozen_string_literal: true

require 'async'
require 'socket'

describe "Patron::Request#cancellation", :session do
  let(:base_url) { "http://localhost:#{HTTP_PORT}" }
  let(:session) { Patron::Session.new(base_url: base_url, timeout: 10) }

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # Flips to canceled from another thread after `delay` seconds
  class LateCancellation
    def initialize(delay = nil)
      @canceled = false
      @thread = Thread.new { sleep delay; @canceled = true } if delay
    end

    def cancel! = @canceled = true
    def canceled? = @canceled
    def join = @thread&.join
  end

  it "refuses anything that cannot be asked" do
    expect { Patron::Request.new(cancellation: Object.new) }.to raise_error(ArgumentError, /canceled\? or #call/)
    expect(Patron::Request.new(cancellation: nil).cancellation).to be_nil
  end

  it "is not a Session attribute, so it never outlives the request it was given to" do
    expect(Patron::Session.new).not_to respond_to(:cancellation=)
    expect(session.build_request(:get, "/test").cancellation).to be_nil
  end

  it "aborts a request canceled in advance without connecting" do
    listener = TCPServer.new("127.0.0.1", 0)
    canceled = LateCancellation.new.tap(&:cancel!)

    expect {
      session.request(:get, "http://127.0.0.1:#{listener.addr[1]}/", {}, cancellation: canceled)
    }.to raise_error(Patron::Aborted, "Request canceled")
    expect { listener.accept_nonblock }.to raise_error(IO::WaitReadable) # nobody knocked
  ensure
    listener&.close
  end

  it "aborts a request in flight when canceled from another thread", :timing do
    cancellation = LateCancellation.new(0.3)
    started = monotonic
    expect { session.request(:get, "/slow", {}, cancellation: cancellation) }.to raise_error(Patron::Aborted) do |error|
      expect(error.curl_code).to eq(42)
    end
    expect(monotonic - started).to be < 1.5 # /slow answers after 5 s
    expect(session.get("/test").status).to eq(200)
  end

  it "aborts during the TLS handshake", :timing do
    # Takes the connection and never says a word, so libcurl sits in the handshake
    listener = TCPServer.new("127.0.0.1", 0)
    acceptor = Thread.new { listener.accept }
    started = monotonic
    expect {
      session.request(:get, "https://127.0.0.1:#{listener.addr[1]}/", {}, cancellation: LateCancellation.new(0.3))
    }.to raise_error(Patron::Aborted)
    expect(monotonic - started).to be < 1.5
  ensure
    acceptor&.kill
    listener&.close
  end

  it "takes a callable too", :timing do
    canceled = false
    canceller = Thread.new { sleep 0.3; canceled = true }
    expect { session.request(:get, "/slow", {}, cancellation: -> { canceled }) }.to raise_error(Patron::Aborted)
    canceller.join
  end

  it "does not touch the next request on the same Session when it fires late" do
    cancellation = LateCancellation.new
    expect(session.request(:get, "/test", {}, cancellation: cancellation).status).to eq(200)
    cancellation.cancel!
    expect(session.get("/test").status).to eq(200)
    expect(session.request(:get, "/test", {}).status).to eq(200)
  end

  it "lets whatever canceled? raises through, and the Session stays usable" do
    exploding = Object.new
    def exploding.canceled? = raise(IOError, "the canceller broke")
    expect { session.request(:get, "/test", {}, cancellation: exploding) }.to raise_error(IOError, "the canceller broke")
    expect(session.get("/test").status).to eq(200)
  end

  it "leaves Session#interrupt working alongside it", :timing do
    interrupter = Thread.new { sleep 0.3; session.interrupt }
    expect {
      session.request(:get, "/slow", {}, cancellation: LateCancellation.new)
    }.to raise_error(Patron::Aborted, "Request interrupted")
    interrupter.join
  end

  it "aborts a stream between two reads", :timing do
    cancellation = LateCancellation.new
    received = 0
    expect {
      session.get_stream("/slow-chunks?count=20&delay=0.2", {}, cancellation: cancellation) do |stream|
        stream.each do |chunk|
          received += chunk.bytesize
          cancellation.cancel!
        end
      end
    }.to raise_error(Patron::Aborted, "Request canceled")
    expect(received).to be > 0
    expect(session.get("/test").status).to eq(200)
  end

  it "aborts a stream waiting for its next chunk", :timing do
    started = monotonic
    expect {
      session.get_stream("/slow-chunks?count=20&delay=0.5", {}, cancellation: LateCancellation.new(0.7)) do |stream|
        stream.each { |_| }
      end
    }.to raise_error(Patron::Aborted)
    expect(monotonic - started).to be < 2
  end

  it "aborts under a Fiber scheduler when another fiber cancels", :fibers, :timing do
    cancellation = LateCancellation.new
    started = monotonic
    Async do |task|
      task.async { sleep 0.3; cancellation.cancel! }
      expect { session.request(:get, "/slow", {}, cancellation: cancellation) }.to raise_error(Patron::Aborted)
      expect(session.get("/test").status).to eq(200)
    end.wait
    expect(monotonic - started).to be < 1.5
  end

  it "aborts in a non-main Ractor", :ractors, :timing do
    skip "Ractor specs need Ruby 4.0+" unless RUBY_VERSION >= "4"
    was = Warning[:experimental]
    Warning[:experimental] = false
    outcome = Ractor.new(base_url) do |base_url|
      canceled = false
      Thread.new { sleep 0.3; canceled = true }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        Patron::Session.new(base_url: base_url).request(:get, "/slow", {}, cancellation: -> { canceled })
        :not_aborted
      rescue Patron::Aborted => e
        [e.message, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
      end
    end.value
    expect(outcome[0]).to eq("Request canceled")
    expect(outcome[1]).to be < 1.5
  ensure
    Warning[:experimental] = was unless was.nil?
  end
end
