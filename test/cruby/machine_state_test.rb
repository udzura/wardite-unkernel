# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require_relative "../../lib/wardite/unkernel/machine_state"

class MachineStateTest < Minitest::Test
  State = Wardite::Unkernel::MachineState
  Arg = Struct.new(:value)
  IRQ = 120

  class Link
    attr_accessor :snapshot_id, :busy
    attr_reader :frames

    def initialize
      @snapshot_id = "1234"
      @frames = []
    end

    def disk_busy? = @busy
    def vsock_packets = 42
    def send_frame(tag, bytes) = @frames << [tag, bytes]
  end

  # Model fresh Wasm data segments even in pages omitted by the writer.
  class Memory
    attr_reader :writes
    def initialize
      @writes = {}
    end

    def read_u8(addr) = addr == 8 ? 2 : 0
    def read_bytes(addr, length) = (addr < 8192 ? "a" : "\0") * length
    def write_bytes(addr, data) = @writes[addr] = data
  end

  def setup
    @state = State.new
    @state.configure("linux", 10, 20, true)
    @state.vsock = [3, 32448].pack("V2")
    @link = Link.new
    @m = Memory.new
    @args = [0, 0, 8, 32768].map { |v| Arg.new(v) }
  end

  def image
    assert_equal 0, @state.capture(@m, @link, @args, "key")
    assert_equal %w[C C C W], @link.frames.map(&:first)
    assert_equal "1234" + [42].pack("V"), @link.frames.last.last
    @link.frames.first(3).map { |_, data| data.delete_prefix("1234") }.join
  end

  def test_round_trip_skips_free_pages_and_zero_fills_holes
    start = @state.monotonic
    bytes = image
    finish = @state.monotonic
    state = State.new
    state.configure("linux", 10, 20, true)
    state.restore(StringIO.new(bytes), @m, IRQ)
    assert_equal @state.vsock, state.vsock
    assert_equal "key", state.pending
    assert_operator state.monotonic, :>=, start
    assert_operator state.monotonic, :<, finish + 1_000_000_000
    assert_equal "a" * 4096 + "\0" * (65536 - 4096), @m.writes[0]
    assert_equal "\0" * 65536, @m.writes[(State::PAGES - 1) * State::PAGE]
    assert_equal "\0" * 4, @m.writes[IRQ]
  end

  def test_rejects_bad_layout
    bytes = image
    [bytes.chop, bytes + "!", bytes[0...-4] + [0].pack("V"),
     bytes[0...-4] + [State::PAGES + 1].pack("V")].each do |bad|
      assert_raises(RuntimeError) { @state.restore(StringIO.new(bad), @m, IRQ) }
    end
    @state.configure("linux", 10, 20, false)
    assert_raises(RuntimeError) { @state.restore(StringIO.new(bytes), @m, IRQ) }
  end

  def test_busy_kernel_and_outstanding_io_do_not_emit_memory
    @args.first.value = -16
    assert_equal(-16, @state.capture(@m, @link, @args, ""))
    @link.snapshot_id = "5678"
    @args.first.value = 0
    @link.busy = true
    assert_equal(-16, @state.capture(@m, @link, @args, ""))
    assert_equal %w[T T], @link.frames.map(&:first)
    assert_match(/1234kernel/, @link.frames.first.last)
    assert_match(/5678devices/, @link.frames.last.last)
  end
end
