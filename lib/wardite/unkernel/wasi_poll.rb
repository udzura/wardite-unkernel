# frozen_string_literal: true

module Wardite
  module Unkernel
    class WasiProgram
      private

      # Preview 1 subscriptions are 48 bytes. Send poll(2) a compact list
      # of guest FDs plus the earliest clock deadline, rounded up to ms.
      # Keep userdata as raw bytes so all 64 bits survive the round trip.
      # @rbs m: Wardite::Memory
      # @rbs a: Array[Integer]
      def poll(m, a)
        input, output, count, used = a
        return 28 unless count.between?(1, 4096)
        return 21 unless m.range?(input, count * 48) && m.range?(output, count * 32) && m.range?(used, 4)
        subscriptions = m.read_bytes(input, count * 48)
        fds = "".b
        timeout = -1
        delays = []
        count.times do |i|
          p = input + i * 48
          tag = m.read_u8(p + 8)
          arg = m.read_u32(p + 16)
          delay = -1
          if tag == 0
            flags = m.read_bytes(p + 40, 2).unpack1("v")
            return 28 if arg > 1 || flags > 1
            delay = m.read_bytes(p + 24, 8).unpack1("Q<")
            delay = [delay - clock(arg), 0].max if flags == 1
            timeout = delay if timeout < 0 || delay < timeout
          elsif tag == 1 || tag == 2
            fds << [arg, tag == 1 ? 1 : 4].pack("V2")
          else
            return 28
          end
          delays << delay
        end

        ms = timeout < 0 ? -1 : (timeout + 999999) / 1000000
        return 61 if ms > 0x7fffffff
        err = request(37, [ms, fds.bytesize / 8].pack("V2") + fds)
        return err unless err == 0
        return 29 unless @response.bytesize == fds.bytesize / 2
        pos = 0
        events = "".b
        count.times do |i|
          tag = subscriptions.getbyte(i * 48 + 8)
          error = flags = 0
          if tag == 0
            next
          else
            bits = @response.byteslice(pos, 4).to_s.unpack1("V")
            pos += 4
            next if bits == 0
            error = 29 if bits & 8 != 0
            error = 8 if bits & 32 != 0
            flags = 1 if bits & 16 != 0
          end
          events << subscriptions.byteslice(i * 48, 8).to_s
          events << [error, tag, flags].pack("vCx13vx6")
        end
        if events.empty?
          count.times do |i|
            next unless timeout >= 0 && delays.fetch(i) == timeout
            events << subscriptions.byteslice(i * 48, 8).to_s << "\0" * 24
          end
        end
        m.write_bytes(output, events)
        m.write_bytes(used, [events.bytesize / 32].pack("V"))
        0
      end
    end
  end
end
