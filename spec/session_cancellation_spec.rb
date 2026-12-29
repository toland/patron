# frozen_string_literal: true

require 'async'
require 'socket'
require 'tmpdir'

describe "Cancelling a request", :session do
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

  describe "set on the Session" do
    it "is nil by default, is checked like the Request's, and nil turns it off again" do
      expect(session.cancellation).to be_nil
      expect(session.build_request(:get, "/test").cancellation).to be_nil
      expect { session.cancellation = Object.new }.to raise_error(ArgumentError, /canceled\? or #call/)
      expect { Patron::Session.new(cancellation: 42) }.to raise_error(ArgumentError)

      session.cancellation = LateCancellation.new.tap(&:cancel!)
      expect { session.get("/test") }.to raise_error(Patron::Aborted, "Request canceled")
      session.cancellation = nil
      expect(session.get("/test").status).to eq(200)
    end

    it "reaches the verb helpers, the streams and the downloads", :timing do
      session.cancellation = LateCancellation.new.tap(&:cancel!)
      expect { session.get("/test", "X-Braceless" => "yes") }.to raise_error(Patron::Aborted)
      expect { session.post("/test", "a=1") }.to raise_error(Patron::Aborted)
      expect { session.put("/test", "a=1") }.to raise_error(Patron::Aborted)
      expect { session.head("/test") }.to raise_error(Patron::Aborted)
      expect { session.get_stream("/test") { |s| s.read } }.to raise_error(Patron::Aborted)
      expect { session.stream(:get, "/test") { |s| s.read } }.to raise_error(Patron::Aborted)
      Dir.mktmpdir do |dir|
        expect { session.get_file("/test", File.join(dir, "body")) }.to raise_error(Patron::Aborted)
      end

      session.cancellation = LateCancellation.new(0.3)
      started = monotonic
      expect { session.get("/slow") }.to raise_error(Patron::Aborted)
      expect(monotonic - started).to be < 1.5
    end

    it "gives way to one given to the request, nil included" do
      session.cancellation = LateCancellation.new.tap(&:cancel!)
      expect(session.request(:get, "/test", {}, cancellation: LateCancellation.new).status).to eq(200)
      expect(session.request(:get, "/test", {}, cancellation: nil).status).to eq(200)
      expect(session.build_request(:get, "/test", cancellation: nil).cancellation).to be_nil

      session.cancellation = nil
      expect {
        session.request(:get, "/test", {}, cancellation: LateCancellation.new.tap(&:cancel!))
      }.to raise_error(Patron::Aborted)
    end

    it "is taken when the request is built" do
      first = LateCancellation.new
      session.cancellation = first
      request = session.build_request(:get, "/test")
      session.cancellation = LateCancellation.new.tap(&:cancel!)
      expect(request.cancellation).to be(first)
      expect(session.__send__(:handle_request, request).status).to eq(200)
    end

    it "refuses to change while a request is in flight, and keeps the old one", :timing do
      first = LateCancellation.new
      session.cancellation = first
      refusal = nil
      changer = Thread.new do
        sleep 0.2
        begin
          session.cancellation = LateCancellation.new
        rescue Patron::Error => e
          refusal = e
        end
        session.cancellation = first # the one already set, so no error
      end
      expect(session.get("/timeout?millis=600").status).to eq(200)
      changer.join
      expect(refusal&.message).to match(/cannot change while it performs a request.*#interrupt/)
      expect(session.cancellation).to be(first)

      replacement = LateCancellation.new
      session.cancellation = replacement
      expect(session.cancellation).to be(replacement)
    end

    it "compares with equal?, so an object that is only == still counts as a change" do
      held, lookalike = LateCancellation.new, LateCancellation.new
      [held, lookalike].each { |c| def c.==(_) = true }
      session.cancellation = held
      expect {
        session.get_stream("/slow-chunks?count=3&delay=0.1") { |_| session.cancellation = lookalike }
      }.to raise_error(Patron::Error, /cannot change/)
      expect(session.cancellation).to be(held)
    end

    it "refuses inside a stream block, and an ensure that restores the old one does not raise again" do
      outer = LateCancellation.new
      session.cancellation = outer
      expect {
        session.get_stream("/slow-chunks?count=3&delay=0.1") do |stream|
          stream.read(1)
          begin
            session.cancellation = LateCancellation.new
          ensure
            session.cancellation = outer
          end
        end
      }.to raise_error(Patron::Error, /cannot change/)
      expect(session.cancellation).to be(outer)
    end

    it "is free to change once a stream block has raised" do
      session.cancellation = LateCancellation.new
      expect {
        session.get_stream("/slow-chunks?count=3&delay=0.1") { |stream| stream.read(1); raise IOError, "consumer broke" }
      }.to raise_error(IOError, "consumer broke")
      session.cancellation = nil
      expect(session.cancellation).to be_nil
    end

    it "is free to change once a request has been canceled" do
      session.cancellation = LateCancellation.new.tap(&:cancel!)
      expect { session.get("/test") }.to raise_error(Patron::Aborted)
      session.cancellation = nil
      expect(session.get("/test").status).to eq(200)
    end

    it "refuses a change from another fiber under a Fiber scheduler", :fibers do
      session.cancellation = LateCancellation.new
      refusal = nil
      Async do |task|
        task.async do
          sleep 0.1
          session.cancellation = LateCancellation.new
        rescue Patron::Error => e
          refusal = e
        end
        expect(session.get("/timeout?millis=400").status).to eq(200)
      end.wait
      expect(refusal).to be_a(Patron::Error)
    end

    it "is shared by a copy of the Session, and shown by inspect" do
      cancellation = LateCancellation.new
      session.cancellation = cancellation
      expect(session.dup.cancellation).to be(cancellation)
      expect(session.clone.cancellation).to be(cancellation)
      expect(session.inspect).to include("cancellation=#<LateCancellation")
    end

    it "survives a GC compaction while a request holds it" do
      skip "no compaction on this Ruby" unless GC.respond_to?(:verify_compaction_references)
      canceled = false
      session.cancellation = -> { canceled }
      compactor = Thread.new do
        sleep 0.1
        GC.verify_compaction_references(expand_heap: true, toward: :empty)
        canceled = true
      rescue NotImplementedError
        canceled = true
      end
      expect { session.get("/slow") }.to raise_error(Patron::Aborted)
      compactor.join
    end
  end
end
