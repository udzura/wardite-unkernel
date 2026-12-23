# frozen_string_literal: true
# rbs_inline: enabled

module Wardite
  module Unkernel
    # The kernel parks its tasks at restartable points. Only linear memory,
    # the clock and device configuration cross the process boundary. Never
    # serialize a Ruby Fiber, a native stack or a compiled code pointer.
    class MachineState
      PAGES = 2048
      PAGE = 65536

      attr_reader :pending
      attr_accessor :vsock

      def initialize
        @identity = @pending = @vsock = "".b
        @bias = 0
      end

      # @rbs banner: String
      def configure(banner, root_size, data_size, network)
        @identity = "WKVM0001".b + [PAGES, root_size, data_size, network ? 1 : 0].pack("VQ<Q<V") + banner
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - @bias
      end

      # C records and disk requests share one ordered pipe. T marks the
      # disk cut: the controller must capture it before the next request.
      # @rbs m: Wardite::Memory
      # @rbs link: DeviceLink
      # @rbs pending: String
      def capture(m, link, args, pending)
        id = link.snapshot_id
        return -16 if id.empty?
        link.snapshot_id = "".b
        code = args.fetch(0).value.to_i
        if code != 0
          ptr = args.fetch(1).value.to_i
          blocker = ptr > 0 ? m.read_bytes(ptr, 64).split("\0").first.to_s : ""
          link.send_frame("T", id + "kernel could not park tasks (#{code}, #{blocker})")
          return -16
        end
        if link.disk_busy? || @vsock.empty? || @identity.empty?
          link.send_frame("T", id + "devices not ready for snapshot")
          return -16
        end
        map = args.fetch(2).value.to_i
        bits = args.fetch(3).value.to_i
        header = @identity + @vsock + [monotonic, pending.bytesize].pack("Q<V")
        link.send_frame("C", id + header + pending)
        zero = "\0".b * 4096
        empty = zero * 16
        PAGES.times do |i|
          # The free map has one bit per 4 KiB Linux page, low bit first.
          buf = "".b
          16.times do |j|
            p = i * 16 + j
            if map > 0 && p < bits && (m.read_u8(map + p / 8) & (1 << (p % 8))) != 0
              buf << zero
            else
              buf << m.read_bytes(p * 4096, 4096)
            end
          end
          link.send_frame("C", id + [i].pack("V") + buf) unless buf == empty
        end
        link.send_frame("C", id + [PAGES].pack("V"))
        # Verify every vsock packet sent by the controller was already
        # consumed at the memory cut before keeping any stream alive.
        link.send_frame("W", id + [link.vsock_packets].pack("V"))
        0
      end

      # @rbs input: IO
      def read(input, length)
        data = input.read(length).to_s
        raise "truncated machine state" unless data.bytesize == length
        data
      end

      # @rbs input: IO
      # @rbs m: Wardite::Memory
      def restore(input, m, irq)
        raise "incompatible kernel or devices" if @identity.empty? || read(input, @identity.bytesize) != @identity
        @vsock = read(input, 8)
        saved = read(input, 8).unpack1("Q<")
        length = read(input, 4).unpack1("V")
        raise "invalid console buffer" if length > 512
        @pending = length == 0 ? "".b : read(input, length)
        # Omitted pages must be zero even where the fresh instance placed
        # Wasm data segments. Strictly increasing indices also bound the work.
        zero = "\0".b * PAGE
        pos = 0
        loop do
          index = read(input, 4).unpack1("V")
          raise "invalid snapshot page" if index < pos || index > PAGES
          while pos < index
            m.write_bytes(pos * PAGE, zero)
            pos += 1
          end
          break if index == PAGES
          m.write_bytes(index * PAGE, read(input, PAGE))
          pos += 1
        end
        raise "trailing snapshot data" unless input.read(1).to_s.empty?
        m.write_bytes(irq, [0].pack("V"))
        @bias = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - saved
      end
    end
  end
end
