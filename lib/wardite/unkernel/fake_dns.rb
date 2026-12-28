# frozen_string_literal: true

module Wardite
  module Unkernel
    # DNS over the relay vsock uses DNS/TCP framing for both transports.
    # Only exact IN A names have records. Never forward a miss to the host resolver.
    class FakeDNS
      PORT = 1053
      MAX_MESSAGE = 4096

      def initialize(addresses)
        @addresses = addresses
        @buffer = +"".b
      end

      def feed(bytes)
        return "".b unless @buffer
        @buffer << bytes
        output = +"".b
        while @buffer.bytesize >= 2
          length = @buffer.unpack1("n")
          if length > MAX_MESSAGE || length < 12
            @buffer = nil
            break
          end
          break if @buffer.bytesize < length + 2
          packet = @buffer.slice!(0, length + 2)
          answer = reply(packet.byteslice(2..))
          output << [answer.bytesize].pack("n") << answer if answer
        end
        output
      end

      def close(_reason) = nil

      private

      def reply(packet)
        id, flags, qd, an, ns, ar = packet.unpack("n6")
        return nil if flags & 0x8000 != 0
        # Preserve RD and the original question, including case. No recursion.
        base = 0x8400 | (flags & 0x0100)
        error = [id, base | 1, 0, 0, 0, 0].pack("n6")
        return error unless flags & 0x7800 == 0 && qd == 1 && an.zero? && ns.zero? && ar <= 1

        # A single uncompressed question has no earlier name to reference.
        pos = 12
        labels = []
        loop do
          n = packet.getbyte(pos)
          return error unless n && n <= 63 && pos + n < 267
          pos += 1
          break if n.zero?
          label = packet.byteslice(pos, n)
          return error unless label && label.bytesize == n && !label.include?(".")
          labels << label
          pos += n
        end
        return error if pos + 4 > packet.bytesize
        type, klass = packet.byteslice(pos, 4).unpack("n2")
        pos += 4
        question = packet.byteslice(12, pos - 12)
        # Accept a single EDNS(0) OPT. Do not reflect untrusted options.
        opt = "".b
        if ar == 1
          return error if pos + 11 > packet.bytesize
          root, rr, _, ttl, size = packet.byteslice(pos, 11).unpack("CnnNn")
          return error unless root.zero? && rr == 41 && ttl & 0xff0000 == 0
          pos += 11 + size
          opt = [0, 41, 1232, 0, 0].pack("CnnNn")
        end
        return error unless pos == packet.bytesize
        ip = @addresses[labels.join(".").downcase]
        code = !ip ? 3 : klass == 1 ? 0 : 5
        answer = "".b
        if code.zero? && type == 1
          # Pointer to the question, A IN, zero TTL across policy changes.
          answer = [0xc00c, 1, 1, 0, 4, *ip.split(".").map(&:to_i)].pack("nnnNnC4")
        end
        [id, base | code, 1, answer.empty? ? 0 : 1, 0, ar].pack("n6") + question + answer + opt
      end
    end
  end
end
