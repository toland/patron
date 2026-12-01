# frozen_string_literal: true

# A hang is the one failure mode CI cannot report. The job sits until its timeout, GitHub kills the
# runner, and the log ends in the middle of an example with nothing in it to go on - which is the
# worst possible outcome for the hangs we actually get, the ones around fork and around a thread
# that is waiting for a child that will not come. These watchdogs turn that silence into a
# backtrace: every thread, the process group, and the name of the example that was running.
#
# Both are off unless the environment asks for them, since a developer running one spec does not
# want a timer, and valgrind's slowdown would trip any limit worth setting:
#
#   PATRON_SPEC_TIMEOUT=180     the whole suite, in seconds
#   PATRON_EXAMPLE_TIMEOUT=30   any single example, in seconds
#
# Tripping one is exit code 99, the same as valgrind's --error-exitcode, because both mean "the
# specs did not get to say anything about this".
module SpecWatchdog
  EXIT_CODE = 99

  class << self
    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def dump(reason)
      $stderr.puts "\n\n#{'=' * 78}\n#{reason}\n#{'=' * 78}"
      $stderr.puts "pid #{Process.pid}, #{Thread.list.size} threads, ruby #{RUBY_VERSION}"
      Thread.list.each do |thread|
        label = thread == Thread.current ? "watchdog (this one)" : thread.inspect
        $stderr.puts "\n-- #{label}#{" name=#{thread.name}" if thread.name}"
        $stderr.puts((thread.backtrace || ["(no backtrace: #{thread.status})"]).join("\n"))
      end
      # The forked test servers live in our process group, and a hang is often one of them
      $stderr.puts "\n-- process group #{Process.getpgrp}"
      $stderr.puts(`ps -o pid,ppid,stat,etime,command -g #{Process.getpgrp} 2>&1`)
      $stderr.flush
    end

    # Our own children, which is where the forked test servers are. exit! skips the at_exit that
    # would normally reap them, and an orphaned server keeps the inherited stdout open - on a
    # runner that means the step hangs on after the specs are gone, which is the whole thing we
    # are trying not to do
    def kill_children
      # The ones the suite knows about, which is all three test servers. pgrep alone races a
      # child that is still being set up, and an escaped server holds the stdout it inherited
      # open, which keeps a CI step alive long after the specs are gone
      (defined?(Fork) ? Fork.all : []).each do |forked|
        forked.kill("KILL")
      rescue StandardError
        nil
      end
      # ... and a sweep for anything an example forked on its own
      `pgrep -P #{Process.pid} 2>/dev/null`.split.each do |pid|
        Process.kill("KILL", Integer(pid))
      rescue StandardError
        nil
      end
    rescue StandardError
      nil
    end

    # Dumps and leaves at once. Process.exit would run at_exit handlers, and one of those is the
    # join on the test servers - the very thing that may be stuck. Nothing the dump does may keep
    # us here: a log pipe that has gone away raises EPIPE out of the write, and that must not be
    # the reason a hung suite stays hung
    def bail(reason)
      begin
        dump(reason)
      rescue Exception
        nil
      end
      kill_children
      exit!(EXIT_CODE)
    end

    def watch_suite(seconds)
      Thread.new do
        Thread.current.name = "suite watchdog"
        sleep seconds
        bail("The suite has been running for #{seconds} s and is being killed")
      end
    end

    def watch_examples(seconds)
      @lock = Mutex.new
      @current = nil
      Thread.new do
        Thread.current.name = "example watchdog"
        loop do
          sleep 1
          description, started_at = @lock.synchronize { @current }
          next unless description
          next if monotonic - started_at < seconds
          bail("#{description.inspect} has been running for #{seconds} s and is being killed")
        end
      end
    end

    def entered(description)
      @lock&.synchronize { @current = [description, monotonic] }
    end

    def left
      @lock&.synchronize { @current = nil }
    end
  end
end

suite_timeout = ENV["PATRON_SPEC_TIMEOUT"].to_f
example_timeout = ENV["PATRON_EXAMPLE_TIMEOUT"].to_f

SpecWatchdog.watch_suite(suite_timeout) if suite_timeout > 0

if example_timeout > 0
  SpecWatchdog.watch_examples(example_timeout)
  RSpec.configure do |config|
    config.before { |example| SpecWatchdog.entered(example.metadata[:full_description]) }
    config.after { SpecWatchdog.left }
  end
end
