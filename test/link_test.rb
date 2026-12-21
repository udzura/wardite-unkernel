# frozen_string_literal: true

require "minitest/autorun"
require_relative "../devices"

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
    @link = DeviceLink.allocate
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
    assert_equal 0, @link.reap
    @responses.write(data.byteslice(6..))
    assert @link.pump(@mem)
    assert_equal [128, 16, 0], Array.new(3) { @link.reap }
    assert_equal "a", @mem.read_bytes(528, 1)
    assert_equal "bcd", @mem.read_bytes(1152, 3)
    assert_equal 12, @mem.read_u32(256)
  end

  def test_reject_bad_segment_before_writing
    @mem.write_bytes(16, [1, 1, 0, 512, 1, 0, 4000, 512].pack("VVQ<Q<VVQ<Q<"))
    assert_equal(-5, @link.submit(@mem, 16))
    assert_nil IO.select([@requests], nil, nil, 0)
  end
end
