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
    @responses.write("Y")
    assert_equal 0, @link.submit(@mem, 16)
    assert_equal ["B", 16, 2, 0, 0], @requests.read(21).unpack("aVVQ<V")
  end

  def test_reject_bad_segment_before_writing
    @mem.write_bytes(16, [1, 1, 0, 512, 1, 0, 4000, 512].pack("VVQ<Q<VVQ<Q<"))
    assert_equal(-5, @link.submit(@mem, 16))
    assert_nil IO.select([@requests], nil, nil, 0)
  end
end
