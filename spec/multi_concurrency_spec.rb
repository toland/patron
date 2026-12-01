# frozen_string_literal: true

require 'async'

# The cross-cutting shapes from the README: a pack inside a thread, inside a reactor task and inside
# a Ractor, and the two hazards that only show up when something else is running alongside the pack -
# a second driver racing it, and a stream block starving the reactor it runs in. These overlap the
# unit specs in multi_spec.rb on purpose: what they add is another concurrency primitive on top.
describe "Patron::Multi under concurrency", :session do
  let(:base_url) { "http://localhost:#{HTTP_PORT}" }

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # The longest any other task on the reactor went without a turn while the block ran
  def longest_tick_gap
    gaps = []
    Async do |task|
      last = monotonic
      ticker = task.async do
        loop do
          sleep 0.01
          now = monotonic
          gaps << now - last
          last = now
        end
      end
      yield task
      # the gap that was still open when the work finished: on a starved reactor the ticker never
      # got a turn to close it itself, which is exactly the case this has to measure
      gaps << monotonic - last
      ticker.stop
    end
    gaps.max
  end

  def build_pool(size:)
    Patron::Pool.new(size: size, timeout: 10) do
      Patron::Session.new(base_url: base_url, timeout: 20, max_connection_age: 3600)
    end
  end

  describe "threads" do
    it "runs a pack per thread out of a Pool, in parallel", :timing do
      pool = build_pool(size: 4).warm_up("/test")
      started = monotonic
      statuses = 4.times.map do
        Thread.new do
          pool.with do |session|
            pack = session.multi
            transfers = 3.times.map { pack.get("/timeout?millis=300") }
            pack.join_all
            transfers.map { |transfer| transfer.response.status }
          end
        end
      end.map(&:value).flatten
      elapsed = monotonic - started

      expect(statuses).to eq([200] * 12)
      expect(elapsed).to be < 2.5 # twelve requests of 0.3 s, four at a time rather than one
      expect(pool.stats).to include(size: 4, created: 4, available: 4)
    ensure
      pool&.shutdown
    end

    it "lets the Session and its pack move to another thread between rounds" do
      session = Patron::Session.new(base_url: base_url, timeout: 20)
      pack = session.multi
      first = pack.get("/test")
      expect {
        Thread.new { Thread.current.report_on_exception = false; pack.join_all }.join
      }.to raise_error(Patron::Error, /another thread/)
      pack.join_all
      expect(first.response.status).to eq(200)

      # nothing is in flight now, so the pack is another thread's to drive
      second = Thread.new { transfer = pack.get("/test"); pack.join_all; transfer.response.status }.value
      expect(second).to eq(200)
    end

    it "refuses a plain request on a Session whose pack is in flight, from another thread" do
      session = Patron::Session.new(base_url: base_url, timeout: 20)
      pack = session.multi
      pack.get("/timeout?millis=400")
      expect {
        Thread.new { Thread.current.report_on_exception = false; session.get("/test") }.join
      }.to raise_error(Patron::Error, /already performing a request/)
      pack.join_all
      expect(session.get("/test").status).to eq(200)
    end
  end

  describe "a reactor", :fibers do
    it "runs a pack per task out of a Pool without blocking the reactor", :timing do
      pool = build_pool(size: 4).warm_up("/test")
      ticks = 0
      statuses = nil
      started = monotonic
      Async do |task|
        ticker = task.async { loop { ticks += 1; sleep 0.02 } }
        statuses = 4.times.map do
          task.async do
            pool.with do |session|
              pack = session.multi
              transfers = 3.times.map { pack.get("/timeout?millis=300") }
              pack.join_all
              transfers.map { |transfer| transfer.response.status }
            end
          end
        end.map(&:wait).flatten
        ticker.stop
      end
      elapsed = monotonic - started

      expect(statuses).to eq([200] * 12)
      expect(elapsed).to be < 2.5
      expect(ticks).to be > 5 # the reactor kept running throughout
    ensure
      pool&.shutdown
    end

    it "refuses a second task as the driver of one pack" do
      Async do |task|
        session = Patron::Session.new(base_url: base_url, timeout: 20)
        pack = session.multi
        transfer = pack.get("/timeout?millis=800")
        driver = task.async { pack.join_all }
        sleep 0.1 # the driver is parked in the scheduler by now
        expect { pack.join_all }.to raise_error(Patron::Error, /another fiber/)
        expect { pack.each { |_| } }.to raise_error(Patron::Error, /another fiber/)
        expect { transfer.join }.to raise_error(Patron::Error, /another fiber/)
        driver.wait
        expect(transfer.response.status).to eq(200)
      end
    end

    it "refuses a plain request on a Session whose pack is in flight, from another task" do
      Async do |task|
        session = Patron::Session.new(base_url: base_url, timeout: 20)
        pack = session.multi
        pack.get("/timeout?millis=400")
        other = task.async do
          session.get("/test")
        rescue Patron::Error => e
          e
        end
        expect(other.wait).to be_a(Patron::Error)
        expect(other.wait.message).to match(/already performing a request/)
        pack.join_all
      end
    end

    # The blocking fibers the stream blocks run in are the price of a block being able to do IO of
    # its own, and this is the bill: whatever the block waits for, the reactor waits for too. What
    # that costs is measured as the longest a reactor task went without a turn, and not as a tick
    # count over the transfer - the drive loop parks in the Fiber scheduler between chunks like a
    # good citizen, the reactor runs freely while it does, and on a slow runner those turns alone
    # outnumber the ones a quick transfer loses.
    it "starves the reactor while a stream block waits, and does not when the waiting moves to a task", :timing do
      session = Patron::Session.new(base_url: base_url, timeout: 0, read_timeout: 20)
      path = "/slow-chunks?count=3&size=8&delay=0.05"

      starved = longest_tick_gap do
        pack = session.multi
        pack.get_stream(path) { |stream| stream.each { sleep 0.4 } } # waiting inside the block
        pack.join_all
      end

      handed_over = longest_tick_gap do |task|
        chunks = Async::Queue.new # unbounded, so the enqueue inside the block never waits
        consumer = task.async { sleep 0.4 while chunks.dequeue }
        pack = session.multi
        pack.get_stream(path) { |stream| stream.each { |chunk| chunks.enqueue(chunk) } }
        pack.join_all
        chunks.enqueue(nil)
        consumer.wait
      end

      # the block's own sleep, a whole 0.4 s of it, during which nothing else on the thread ran
      expect(starved).to be > 0.3
      expect(handed_over).to be < starved / 2
    end
  end

  # Ruby 4.0 changed the Ractor API (Ractor::Port, #value, #join), and that is the one we target
  describe "Ractors", :ractors do
    before(:all) { skip "Ractor specs need Ruby 4.0+" unless RUBY_VERSION >= "4" }

    around do |example|
      was = Warning[:experimental]
      Warning[:experimental] = false
      example.run
    ensure
      Warning[:experimental] = was
    end

    it "runs a pack inside a non-main Ractor, one Session each" do
      # Everything stays inline and loops with `while`: a block inside the Ractor's block would have
      # to be isolated, and Ruby refuses to isolate one that closes over the locals around it
      ractors = 2.times.map do |index|
        Ractor.new(base_url, index) do |base, i|
          session = Patron::Session.new(base_url: base, timeout: 20)
          pack = session.multi
          transfers = []
          n = 0
          while n < 3
            transfers << pack.get("/timeout?millis=200")
            n += 1
          end
          pack.join_all
          statuses = []
          n = 0
          while n < transfers.size
            statuses << transfers[n].response.status
            n += 1
          end
          [i, statuses]
        end
      end

      expect(ractors.map(&:value).sort).to eq([[0, [200, 200, 200]], [1, [200, 200, 200]]])
    end
  end
end
