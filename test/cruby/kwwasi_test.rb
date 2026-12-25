# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/kwwasi"

class KwWasiTest < Minitest::Test
  include Wardite::Unkernel

  def setup
    @out = Queue.new
    @link = KwWasi.new(-> (packet) { @out << packet })
    @wasm = "\0asm\1\0\0\0".b
    @identity = [@wasm.size, 0, 0, 0, 0, 1].pack("Q<6")
    @start = [3, 1, 0, 1].pack("V4") + @identity + [2, 3].pack("Q<2") +
      [1].pack("V") + "a" + [3, 1].pack("V2") + "/"
  end

  def frame(op, bytes)
    [op, bytes.bytesize].pack("V2") + bytes
  end

  def take
    @out.pop(timeout: 2) || flunk("no response")
  end

  def upload
    frame(1, @start) + frame(5, @wasm) + frame(6, @identity)
  end

  def test_fragmentation_and_coalescing
    thread = Thread.new do
      @link.serve do |start, wasm, time|
        assert_equal @start, start
        assert_equal @wasm, wasm
        assert_operator time, :>, 0
        assert_equal [0, 1].pack("V2"), @link.exchange(18, "write")
        [7, ""]
      end
    end
    frame(1, @start).each_byte { |b| @link.feed(b.chr) }
    assert_equal [4, 20, 1], take.unpack("V3")
    @link.feed(frame(5, @wasm[0, 3]) + frame(5, @wasm[3..]) + frame(6, @identity))
    assert_equal frame(18, "write"), take
    @link.feed(frame(2, [0, 1].pack("V2")))
    assert_equal frame(3, [7].pack("V")), take
    thread.value
  ensure
    @link.close(:exit)
  end

  def test_bad_version
    @start[0, 4] = [99].pack("V")
    @link.feed(upload)
    @link.serve { flunk }
    assert_equal [3, 126], take.unpack("Vx4V")
  end

  def test_bound_frame_before_waiting_for_payload
    @link.feed([1, 0xffffffff].pack("V2"))
    @link.serve { flunk }
    assert_match(/oversized/, take)
  end

  def test_module_must_match_size
    @link.feed(frame(1, @start) + frame(5, @wasm + "more"))
    @link.serve { flunk }
    take
    assert_match(/chunk/, take)
  end

  def test_connection_close_unblocks_wait
    thread = Thread.new { @link.serve { flunk } }
    @link.feed(frame(1, @start))
    take
    @link.close(:closed)
    assert thread.join(2)
    assert_empty @out
  end
end
