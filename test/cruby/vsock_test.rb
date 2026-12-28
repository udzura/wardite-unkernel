# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel"

class VsockTest < Minitest::Test
  include Wardite::Unkernel

  def setup
    @sent = []
    @host = Vsock.new(3, 256) { |packet| @sent << packet }
    @tty = Tty.new(["echo", "a b"], "abc", "")
    @stream = @host.connect(Tty::PORT, @tty)
  end

  def deliver(op, data = "".b, window: 512, ack: 0)
    header = [3, 2, Tty::PORT, @stream.local, data.bytesize, 1, op, 0, window, ack]
    @host.receive(header.pack(Vsock::HEADER) + data)
  end

  def test_wait_for_credit_before_sending_more
    assert_equal Vsock::REQUEST, @sent.shift.unpack(Vsock::HEADER)[6]
    deliver(Vsock::RESPONSE, window: 3)
    assert_equal 3, @sent.last.bytesize - 44
    deliver(Vsock::CREDIT, window: 3)
    assert_equal 1, @sent.length
    deliver(Vsock::CREDIT, ack: 3)
    assert_equal @tty.open, @sent.map { |p| p.byteslice(44..) }.join
  end

  def test_stdin_waits_for_opened_and_uses_4k_frames
    tty = Tty.new(["cat"], "x" * 8193, "")
    assert_equal tty.open.bytesize, tty.open.unpack1("@2v") + 4
    opened = [1, 1, 14, 1, 5, 100, -1].pack("CCvvV3")
    assert_empty tty.feed(opened.byteslice(0, 7))
    data = tty.feed(opened.byteslice(7..))
    [4096, 4096, 1].each do |n|
      assert_equal [2, 1, n], data.slice!(0, 4).unpack("CCv")
      assert_equal "x" * n, data.slice!(0, n)
    end
    assert_equal [7, 1, 0], data.unpack("CCv")
    assert_raises(IOError) { tty.feed(opened) }
  end

  def test_segmented_frames_channels_and_signal
    deliver(Vsock::RESPONSE)
    frames = [[2, "out"], [8, "err"], [4, [1, 15, 0].pack("C3")]]
    bytes = frames.map { |type, str| [type, 1, str.bytesize].pack("CCv") + str }.join
    bytes.each_byte { |b| deliver(Vsock::DATA, b.chr) }
    r = @tty.events.pop(true)
    assert_equal ["out", "err", nil, 15], r.to_a
    refute r.success?
    refute_equal Vsock::CREDIT, @sent.last.unpack(Vsock::HEADER)[6]
    deliver(Vsock::QUERY)
    assert_equal bytes.bytesize, @sent.last.unpack(Vsock::HEADER).last
  end

  def test_keep_only_started_commands_and_grant_credit_to_inherited_output
    assert_raises(IOError) { @host.snapshot_commands(@sent.size) }
    deliver(Vsock::RESPONSE)
    assert_raises(IOError) { @host.snapshot_commands(@sent.size) }
    opened = [1, 1, 14, 1, 5, 100, -1].pack("CCvvV3")
    deliver(Vsock::DATA, opened)
    assert_raises(IOError) { @host.snapshot_commands(@sent.size - 1) }
    commands = @host.snapshot_commands(@sent.size)
    assert_equal [@stream.local], commands.map { |s| s["local"] }

    @sent.clear
    @host = Vsock.new(3, 256) { |packet| @sent << packet }
    @host.restore_commands(commands)
    deliver(Vsock::DATA, "x" * 100, window: 128)
    credit = @sent.last.unpack(Vsock::HEADER)
    assert_equal Vsock::CREDIT, credit[6]
    assert_equal opened.bytesize + 100, credit.last
    assert_equal commands.first["local"], @host.snapshot_commands(1).first["local"]
    deliver(Vsock::RESET)
    assert_empty @host.snapshot_commands(1)
    refute_equal @stream.local, @host.connect(Tty::PORT, @tty).local
  end

  def test_refusal_before_connect
    deliver(Vsock::RESET)
    assert_equal :refused, @tty.events.pop(true)
  end

  def test_reject_nul
    assert_raises(ArgumentError) { Tty.new(["a\0b"], "", "") }
  end
end

class AsyncVsockTest < Minitest::Test
  include Wardite::Unkernel

  def deliver(op, window: 4, ack: 0)
    @vsock.receive([3, 2, 4097, 1021, 0, 1, op, 0, window, ack].pack(Vsock::HEADER))
  end

  def test_delayed_replies_follow_credits_and_cannot_cross_connections
    packets = []
    writers = []
    @vsock = Vsock.new(3, 47) { |packet| packets << packet.byteslice(44..) }
    @vsock.listen_async(1021) { |writer| writers << writer; Tty::Drain.new }
    deliver(Vsock::REQUEST)
    assert Thread.new { writers.first.call("abcdef") }.value
    assert_equal ["", "abc", "d"], packets
    deliver(Vsock::CREDIT, ack: 2)
    assert_equal "ef", packets.last
    deliver(Vsock::RESET)
    deliver(Vsock::REQUEST)
    refute writers.first.call("late")
    assert writers.last.call("new")
    assert_equal ["", "abc", "d", "ef", "", "new"], packets
    @vsock.close
    refute writers.last.call("after shutdown")
  end
end

class VsockPipeTest < Minitest::Test
  include Wardite::Unkernel

  def setup
    @sent = []
    @mux = Vsock.new(3, 1024) { |packet| @sent << packet }
    @mux.listen_pipe(1054) { |pipe| @pipe = pipe }
    deliver(Vsock::REQUEST)
  end

  def deliver(op, data = "".b, ack: 0, flags: 0)
    header = [3, 2, 4242, 1054, data.bytesize, 1, op, flags, 4, ack]
    @mux.receive(header.pack(Vsock::HEADER) + data)
  end

  def last
    @sent.last.unpack(Vsock::HEADER)
  end

  def test_worker_read_controls_credits_and_half_close
    deliver(Vsock::DATA, "abcdef")
    deliver(Vsock::QUERY)
    assert_equal 0, last.last
    assert_equal "ab", @pipe.readpartial(2)
    deliver(Vsock::QUERY)
    assert_equal 2, last.last
    deliver(Vsock::SHUTDOWN, flags: 2)
    assert_equal "cdef", @pipe.readpartial(32)
    assert_raises(EOFError) { @pipe.readpartial(32) }
    assert_equal 6, @pipe.write("abcdef")
    assert_equal "abcd", @sent.last.byteslice(44..)
    deliver(Vsock::CREDIT, ack: 4)
    assert_equal "ef", @sent.last.byteslice(44..)
    @pipe.close_write
    assert_equal [Vsock::SHUTDOWN, 3], last[6, 2]
  end

  def test_unlisten_cancels_writes_and_removes_routes
    @pipe.write("blocked")
    old = @pipe
    @mux.unlisten(1054)
    assert_equal Vsock::RESET, last[6]
    assert_raises(IOError) { old.write("late") }
    assert_raises(EOFError) { old.readpartial(32) }
    deliver(Vsock::REQUEST)
    assert_equal Vsock::RESET, last[6]
  end

  def test_overflow_resets_only_the_requesting_stream
    deliver(Vsock::DATA, "x" * (Vsock::WINDOW + 1))
    assert_equal Vsock::RESET, last[6]
    deliver(Vsock::REQUEST)
    assert_equal Vsock::RESPONSE, last[6]
    @mux.unlisten(1054)
    @mux.listen(1054, pending_limit: 8) { Class.new { def feed(b) = b; def close(reason) = nil }.new }
    deliver(Vsock::REQUEST)
    deliver(Vsock::DATA, "too large")
    assert_equal Vsock::RESET, last[6]
  end
end
