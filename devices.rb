# frozen_string_literal: true
# rbs_inline: enabled

# Dedicated pipes to the optional Ruby device process. The terminal stays
# on fd 0/1. A frame is a one-byte tag, a u32le length and binary data.
class DeviceLink
  attr_reader :size

  def initialize(template)
    @reader = IO.new(3, "rb")
    @writer = IO.new(4, "wb")
    send_frame("I", template)
    @size = @reader.read(8).to_s.unpack1("Q<")
  end

  def send_frame(tag, bytes)
    @writer.write(tag + [bytes.bytesize].pack("V") + bytes)
    @writer.flush
  end

  # @rbs m: Wardite::Memory
  def submit(m, p)
    op = m.read_u32(p + 4)
    return -95 if op > 2
    # Linux may use sector ~0 for a flush. It carries no data range.
    return -5 if op != 2 && m.read_u32(p + 12) != 0
    return -5 if m.read_u32(p + 20) != 0
    offset = op == 2 ? 0 : m.read_u32(p + 8) * 512
    length = m.read_u32(p + 16)
    count = m.read_u32(p + 24)
    return -5 if count > 128 || length > 524288 || offset + length > @size
    return -5 if op == 2 && (count != 0 || length != 0)
    return -5 unless m.range?(p + 32, count * 16)
    addresses = [] #: Array[Integer]
    lengths = [] #: Array[Integer]
    total = 0
    count.times do |i|
      q = p + 32 + i * 16
      addr = m.read_u32(q)
      len = m.read_u32(q + 8)
      return -5 if m.read_u32(q + 4) != 0 || m.read_u32(q + 12) != 0 || !m.range?(addr, len)
      addresses << addr
      lengths << len
      total += len
    end
    return -5 unless total == length

    data = [op, offset, length].pack("VQ<V")
    if op == 1
      count.times { |i| data << m.read_bytes(addresses.fetch(i), lengths.fetch(i)) }
    end
    send_frame("B", data)
    return -5 unless @reader.read(1) == "Y"
    if op == 0
      bytes = @reader.read(length).to_s
      raise "short disk read" unless bytes.bytesize == length
      pos = 0
      count.times do |i|
        len = lengths.fetch(i)
        m.write_bytes(addresses.fetch(i), bytes.byteslice(pos, len).to_s)
        pos += len
      end
    end
    0
  end
end
