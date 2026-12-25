# frozen_string_literal: true

require "minitest/autorun"
require "rbconfig"
require_relative "../../lib/wardite/unkernel"

class MemoryStatsTest < Minitest::Test
  include Wardite::Unkernel

  # A custom host on the real device pipes, without a kernel or kwtty.
  def boot(body, ready: MemoryStats::CAPABILITY)
    script = <<~RUBY
      input = IO.new(3, "rb")
      output = IO.new(4, "wb")
      output.sync = true
      def output.send_frame(tag, data)
        write(tag + [data.bytesize].pack("V") + data)
      end
      def input.request
        raise unless read(5) == ["G", 4].pack("aV")
        read(4)
      end
      output.send_frame("S", [3, 512].pack("V2"))
      output.send_frame("R", #{ready.inspect})
      #{body}
    RUBY
    @guest = Session.new(commands: true, timeout: 5, host_command: [RbConfig.ruby, "-e", script]).start
  end

  def teardown
    @guest&.stop
  end

  def test_timeout_and_out_of_order_replies
    boot <<~'RUBY'
      stale = input.request
      a = input.request
      b = input.request
      output.send_frame("G", stale)
      counters = Array.new(25, 0) # memory-v1
      counters[0] = 2
      output.send_frame("G", b + counters.pack("Q<*"))
      counters[0] = 1
      output.send_frame("G", a + counters.pack("Q<*"))
      input.read
    RUBY
    assert_raises(Timeout::Error) { @guest.memory_stats(timeout: 0.01) }
    threads = 2.times.map { Thread.new { @guest.memory_stats } }
    samples = threads.map(&:value)
    assert_equal [1, 2], samples.map { |s| s[:kernel][:linear_memory_bytes] }.sort
    assert_equal false, samples.first[:kwemu][:enabled]
  end

  def test_bad_reply_only_fails_that_query_and_exit_wakes_waiter
    boot <<~'RUBY'
      output.send_frame("G", input.request + "truncated")
      input.request
    RUBY
    assert_raises(IOError) { @guest.memory_stats }
    assert_raises(EOFError) { @guest.memory_stats }
    assert_equal 0, @guest.wait
    assert_raises(IOError) { @guest.memory_stats }
  end

  def test_old_host_receives_no_unknown_device_packets
    boot 'exit(input.read(1) ? 1 : 0)', ready: ""
    error = assert_raises(IOError) { @guest.memory_stats }
    assert_match(/does not support/, error.message)
    assert @guest.alive?
  end
end
