# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/kwnet"

class KwnetTest < Minitest::Test
  Net = Wardite::Unkernel::Kwnet

  def test_segment_tcp_and_repair_checksums
    body = "x".b * 4001
    eth = "\0".b * 12 + [0x0800].pack("n")
    ip = [0x4500, 40 + body.size, 65535, 0x4000, 64, 6, 0, 0x0a00020f, 0x0a000202].pack("n4CCnN2")
    tcp = [44444, 80, 1000, 900, 0x5019, 65535, 0, 0].pack("n2N2n4")
    frames = []
    Net.transmit(eth + ip + tcp + body) { |f| frames << f }
    assert_equal [1514, 1514, 1135], frames.map(&:bytesize)
    assert_equal [1000, 2460, 3920], frames.map { |f| f.unpack1("@38N") }
    assert_equal [16, 16, 25], frames.map { |f| f.getbyte(47) }
    assert_equal body, frames.map { |f| f.byteslice(54..) }.join
    frames.each do |f|
      assert_equal 0, Net.checksum(f.byteslice(14, 20))
      pseudo = ip.byteslice(12..) + [6, f.size - 34].pack("n2")
      assert_equal 0, Net.checksum(pseudo + f.byteslice(34..))
    end
  end

  def test_truncated_frame
    Net.transmit("\0".b * 10) { flunk "sent truncated packet" }
    assert_equal 0x220d, Net.checksum([0x0001, 0xf203, 0xf4f5, 0xf6f7].pack("n4"))
  end
end
