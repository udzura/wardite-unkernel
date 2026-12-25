# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/devices"
require_relative "../../lib/wardite/unkernel/kwemu"

class LinkTest < Minitest::Test
  class Memory
    attr_reader :bytes

    def initialize
      @bytes = "\0".b * 4096
    end

    def read_u32(p) = @bytes.unpack1("@#{p}V")
    def read_bytes(p, n) = @bytes.byteslice(p, n)
    def write_bytes(p, data) = @bytes[p, data.bytesize] = data
    def range?(p, n) = p >= 0 && n >= 0 && p + n <= @bytes.bytesize
  end

  def setup
    @mem = Memory.new
    @link = Wardite::Unkernel::DeviceLink.allocate
    @link.reset_queues
    @link.irq = 256
    @link.instance_variable_set(:@size, 16384)
    @requests, w = IO.pipe
    r, @responses = IO.pipe
    @link.instance_variable_set(:@reader, r)
    @link.instance_variable_set(:@writer, w)
  end

  def teardown
    [@requests, @responses, @link.instance_variable_get(:@reader), @link.instance_variable_get(:@writer)].each(&:close)
  end

  def test_memory_request_preserves_guest_memory_and_separates_linked_code
    stats = Wardite::Unkernel::MemoryStats
    kernel = stats::RUNTIME.to_h { |key| [key, 0] }.merge(linear_memory_bytes: 1 << 33, mir_bytecode_bytes: 16)
    linked = stats::LINKED.to_h { |key| [key, 0] }.merge(linked_instances: 1, mir_bytecode_bytes: 8)
    vm = Struct.new(:memory_stats, :linked_memory_stats).new(kernel, linked)
    @link.memory_stats = stats.new(vm, Wardite::Unkernel::Kwemu.new(true), 421, 1080)
    before = @mem.bytes.dup
    @responses.write(["G", 4, 99].pack("aVV"))
    assert @link.pump(@mem)
    tag, length, id = @requests.read(9).unpack("aVV")
    assert_equal ["G", 99], [tag, id]
    sample = stats.decode(@requests.read(length - 4))
    assert_equal kernel, sample[:kernel]
    assert_equal linked.merge(enabled: true, compiled: 0, failed: 0, freed: 0, active_slots: 0), sample[:kwemu]
    assert_equal({initrd_bytes: 421, root_image_bytes: 1080}, sample[:host])
    assert_equal before, @mem.bytes
    refute @link.busy?
  end

  def test_snapshot_request_preserves_other_interrupts
    @mem.write_bytes(256, [4].pack("V"))
    @responses.write(["Q", 4, 99].pack("aVV"))
    assert @link.pump(@mem)
    assert_equal [99].pack("V"), @link.snapshot_id
    assert_equal 260, @mem.read_u32(256)
    refute @link.disk_busy?
  end

  def test_snapshot_waits_for_earlier_vsock_packets
    @responses.write(["V", 1, "x", "V", 1, "y", "Q", 4, 7].pack("aVaaVaaVV"))
    assert @link.pump(@mem)
    assert_equal 64, @mem.read_u32(256)
    @mem.write_bytes(256, [0].pack("V"))
    assert_equal 1, @link.vsock_receive(@mem, 64, 1)
    assert_equal 0, @mem.read_u32(256)
    assert_equal 1, @link.vsock_receive(@mem, 64, 1)
    assert_equal 256, @mem.read_u32(256)
    assert_equal 2, @link.vsock_packets
  end

  def test_flush_ignores_unused_sector
    @mem.write_bytes(16, [1, 2, -1, 0, 0].pack("VVQ<Q<V"))
    assert_equal 1, @link.submit(@mem, 16)
    assert_equal ["B", 20, 16, 2, 0, 0], @requests.read(25).unpack("aVVVQ<V")
    assert_equal 0, @link.reap
    @responses.write(["B", 5, 16, 1].pack("aVVC"))
    assert @link.pump(@mem)
    assert_equal 16, @link.reap
    assert_equal 0xffff_fffb, @mem.read_u32(44)
    assert_equal 0, @link.reap
  end

  def test_partial_read_then_coalesced_completions_preserve_irq_bits
    @mem.write_bytes(256, [4].pack("V"))
    [16, 128].each do |p|
      @mem.write_bytes(p, [1, 0, 0, 4, 2, 0, p+512, 1, p+1024, 3].pack("VVQ<Q<VVQ<4"))
      assert_equal 1, @link.submit(@mem, p)
    end
    data = [128, 16].map { |p| ["B", 9, p, 0, "abcd"].pack("aVVCa4") }.join
    @responses.write(data.byteslice(0, 6))
    refute @link.pump(@mem)
    assert @link.busy?
    assert_equal 0, @link.reap
    @responses.write(data.byteslice(6..))
    assert @link.pump(@mem)
    assert_equal [128, 16, 0], Array.new(3) { @link.reap }
    refute @link.busy?
    assert_equal "a", @mem.read_bytes(528, 1)
    assert_equal "bcd", @mem.read_bytes(1152, 3)
    assert_equal 12, @mem.read_u32(256)
  end

  def test_input_precedes_a_frame_and_cannot_starve_it
    key = ["K", 12, 0, 1, 30, 0, 1].pack("aVv4l<")
    @link.framebuffer(@mem, 1024, 2, 1, 8, 0x34325258)
    @requests.read(21)
    @responses.write(["P", 0].pack("aV") + key)
    assert @link.pump(@mem)
    assert_equal 32, @mem.read_u32(256)
    assert @link.frame_pending
    assert_nil IO.select([@requests], nil, nil, 0)
    @mem.write_bytes(1024, "updated!")
    @responses.write(key)
    assert @link.pump(@mem)
    refute @link.frame_pending
    assert_equal ["F", 8, "updated!"], @requests.read(13).unpack("aVa8")
    assert_equal 2, @link.input_read(@mem, 512, 4)
  end

  def test_task_switch_polls_input_but_does_not_send_video
    key = [0, 1, 30, 0, 1].pack("v4l<")
    @mem.write_bytes(256, [4].pack("V"))
    @responses.write(["P", 0, "K", key.size].pack("aVaV") + key)
    @link.scheduling_point(@mem)
    assert_equal 4, @mem.read_u32(256)
    @link.framebuffer(@mem, 1024, 2, 1, 8, 0x34325258)
    @requests.read(21)
    @link.scheduling_point(@mem)
    assert_equal 36, @mem.read_u32(256)
    assert_equal 1, @link.input_read(@mem, 512, 1)
    assert_equal key, @mem.read_bytes(512, 12)
    @link.scheduling_point(@mem)
    assert @link.frame_pending
    assert_nil IO.select([@requests], nil, nil, 0)
    assert @link.pump(@mem)
    assert_equal ["F", 8], @requests.read(13).unpack("aV")
  end

  def test_deferred_frame_needs_no_other_device_traffic
    @responses.write(["K", 12, 0, 1, 30, 0, 1, "P", 0].pack("aVv4l<aV"))
    assert @link.pump(@mem)
    assert @link.frame_pending
    assert @link.pump(@mem)
    assert_equal ["F", 0], @requests.read(5).unpack("aV")
    refute @link.pump(@mem)
  end

  def test_input_irq_and_split_read
    key = [0, 1, 30, 0, 1].pack("v4l<")
    sync = "\0" * 12
    @responses.write(["K", 24].pack("aV") + key + sync)
    assert @link.pump(@mem)
    assert_equal 32, @mem.read_u32(256)
    assert_equal 1, @link.input_read(@mem, 512, 1)
    assert_equal key, @mem.read_bytes(512, 12)
    assert_equal 1, @link.input_read(@mem, 512, 2)
    assert_equal sync, @mem.read_bytes(512, 12)
    assert_equal 0, @link.input_read(@mem, 512, 2)
  end

  def frame
    @responses.write(["P", 0].pack("aV"))
    assert @link.pump(@mem)
    tag, length = @requests.read(5).unpack("aV")
    [tag, @requests.read(length)]
  end

  def test_sparse_full_and_unchanged_frames_with_padding
    @link.framebuffer(@mem, 1024, 2, 10, 12, 0x34325258)
    @requests.read(21)
    assert_equal ["F", "\0" * 120], frame
    assert_equal ["D", ""], frame
    @mem.write_bytes(1024 + 12, "x" * 24)
    @mem.write_bytes(1024 + 119, "z")
    rows = [1, 2, "x" * 24, 9, 1, "\0" * 11 + "z"].pack("V2a24V2a12")
    assert_equal ["D", rows], frame
    assert_equal ["D", ""], frame
    @mem.write_bytes(1024, "a" * 120)
    assert_equal ["F", "a" * 120], frame
    @link.framebuffer(@mem, 1024, 2, 10, 12, 0x34325258)
    @requests.read(21)
    assert_equal ["F", "a" * 120], frame
  end

  def test_framebuffer_rejects_bad_ranges_and_clears_on_detach
    @link.framebuffer(@mem, 4092, 2, 1, 8, 0x34325258)
    assert_equal ["A", 0], @requests.read(5).unpack("aV")
    @mem.write_bytes(1024, "12345678")
    @link.framebuffer(@mem, 1024, 2, 1, 8, 0x34325258)
    assert_equal ["A", 16, 2, 1, 8, 0x34325258], @requests.read(21).unpack("aV5")
    @responses.write(["P", 0].pack("aV"))
    assert @link.pump(@mem)
    assert_equal ["F", 8, "12345678"], @requests.read(13).unpack("aVa8")
    @link.framebuffer(@mem, 0, 0, 0, 0, 0)
    assert_equal ["A", 0], @requests.read(5).unpack("aV")
    @responses.write(["P", 0].pack("aV"))
    assert @link.pump(@mem)
    assert_equal ["F", 0], @requests.read(5).unpack("aV")
  end

  def test_reject_bad_segment_before_writing
    @mem.write_bytes(16, [1, 1, 0, 512, 1, 0, 4000, 512].pack("VVQ<Q<VVQ<Q<"))
    assert_equal(-5, @link.submit(@mem, 16))
    assert_nil IO.select([@requests], nil, nil, 0)
  end
end
