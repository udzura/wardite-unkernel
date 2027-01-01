# frozen_string_literal: true
# rbs_inline: enabled

require_relative "memory_stats"

module Wardite
  module Unkernel
    # Dedicated pipes to the optional Ruby device process. The terminal stays
    # on fd 0/1. A frame is a one-byte tag, a u32le length and binary data.
    class DeviceLink
      attr_reader :size, :reader, :frame_pending, :vsock_packets
      attr_accessor :irq, :snapshot_id
      attr_writer :memory_stats #: MemoryStats?
      attr_writer :irq_access

      # @rbs @pending: Hash[Integer, Array[Integer]]
      # @rbs @done: Array[Integer]
      def reset_queues
        self.memory_stats = nil
        @pending = {}
        @done = []
        @irq = 0
        @snapshot_id = "".b
        @vsock_packets = 0
        @snapshot_deferred = false
        @buffer = "".b
        @vsock = [] #: Array[String]
        @network = [] #: Array[String]
        @pixels = @pixel_size = @stride = 0
        @previous = "".b
        @input = "".b
        @frame_pending = false
      end

      def initialize(template)
        reset_queues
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

        return -5 if @pending.key?(p) || @pending.size >= 256
        data = [p, op, offset, length].pack("VVQ<V")
        if op == 1
          count.times { |i| data << m.read_bytes(addresses.fetch(i), lengths.fetch(i)) }
        end
        # Only the VM thread touches guest memory. Save a copy of the scatter
        # list before returning control to Linux.
        @pending[p] = op == 0 ? addresses + lengths : []
        send_frame("B", data)
        1
      end

      # @rbs m: Wardite::Memory
      def framebuffer(m, addr, width, height, stride, format)
        @pixels = @pixel_size = 0
        @previous = "".b
        if addr != 0 && width > 0 && height > 0 && stride >= width * 4 &&
            stride * height <= 4194304 && m.range?(addr, stride * height) &&
            (format == 0x34325258 || format == 0x34325241)
          @pixels = addr
          @stride = stride
          @pixel_size = stride * height
          send_frame("A", [width, height, stride, format].pack("V4"))
        else
          send_frame("A", "".b)
        end
        0
      end

      # D consists of consecutive (first row, row count, bytes) runs. Include
      # padding so the controller's raw pixels always match the guest buffer.
      # @rbs frame: String
      # @rbs return: String
      def changed_rows(frame)
        changes = +"".b
        row = 0
        start = -1
        height = frame.bytesize / @stride
        while row <= height
          offset = row * @stride
          if row < height && frame.byteslice(offset, @stride) != @previous.byteslice(offset, @stride)
            start = row if start < 0
          elsif start >= 0
            changes << [start, row - start].pack("V2")
            changes << frame.byteslice(start * @stride, (row - start) * @stride).to_s
            start = -1
          end
          row += 1
        end
        changes
      end

      # @rbs m: Wardite::Memory
      def send_pixels(m)
        frame = @pixels == 0 ? "".b : m.read_bytes(@pixels, @pixel_size)
        tag = "F"
        payload = frame
        unless @previous.empty?
          if frame == @previous
            send_frame("D", "".b)
            return
          end
          changes = changed_rows(frame)
          if changes.bytesize < frame.bytesize
            tag = "D"
            payload = changes
          end
        end
        @previous = frame
        @writer.write(tag + [payload.bytesize].pack("V"))
        @writer.write(payload) unless payload.empty?
        @writer.flush
      end

      # @rbs m: Wardite::Memory
      def input_read(m, addr, max)
        count = @input.bytesize / 12
        count = max if max < count
        if count > 0
          m.write_bytes(addr, @input.byteslice(0, count * 12).to_s)
          @input = @input.byteslice(count * 12, @input.bytesize).to_s
        end
        count
      end

      def net_length
        @network.empty? ? 0 : @network.fetch(0).bytesize
      end

      # @rbs m: Wardite::Memory
      def net_receive(m, addr, max)
        packet = @network.shift
        return 0 unless packet
        m.write_bytes(addr, packet.byteslice(0, max).to_s) if addr != 0
        packet.bytesize
      end

      def vsock_length
        @vsock.empty? ? 0 : @vsock.fetch(0).bytesize
      end

      # @rbs m: Wardite::Memory
      def vsock_receive(m, addr, max)
        packet = @vsock.shift
        return 0 unless packet
        @vsock_packets = (@vsock_packets + 1) & 0xffff_ffff
        if @snapshot_deferred && @vsock.empty?
          @snapshot_deferred = false
          raise_irq(m, 8)
        end
        m.write_bytes(addr, packet.byteslice(0, max).to_s) if addr != 0
        packet.bytesize
      end

      def disk_busy?
        !@pending.empty? || !@done.empty?
      end

      def busy?
        disk_busy? || !@buffer.empty? || !@network.empty? || !@vsock.empty? ||
          !@input.empty? || !@snapshot_id.empty? || @frame_pending
      end

      def reap
        @done.shift || 0
      end

      # @rbs m: Wardite::Memory
      def raise_irq(m, bit)
        if (access = @irq_access)
          # CPU 1 may be raising an IPI in this word at the same time.
          site = Wardite::Efflorescence::AtomicSite.new(Wardite::Efflorescence::AtomicSite::OR, 0, 0, [0, 1])
          access.atomic(site, [@irq, 1 << bit])
        else
          m.write_bytes(@irq, [m.read_u32(@irq) | (1 << bit)].pack("V"))
        end
      end

      # @rbs m: Wardite::Memory
      def complete(m, body)
        p = body.unpack1("V")
        segments = @pending.delete(p) || raise("unknown block completion")
        status = body.getbyte(4) == 0 ? 0 : -5
        if status == 0
          pos = 5
          count = segments.length / 2
          count.times do |i|
            len = segments.fetch(count + i)
            raise "short block response" if pos + len > body.bytesize
            m.write_bytes(segments.fetch(i), body.byteslice(pos, len).to_s)
            pos += len
          end
          raise "long block response" unless pos == body.bytesize
        end
        m.write_bytes(p + 28, [status].pack("V"))
        @done << p
        raise_irq(m, 3)
      end

      # A failed sample must not take down the guest. An empty reply with
      # the same request ID signals the error to the controller.
      def report_memory(id)
        stats = @memory_stats
        payload = begin
          stats ? stats.encode : "".b
        rescue StandardError
          "".b
        end
        send_frame("G", id + payload)
      end

      # Read at most one pipe chunk at a time. An incomplete frame must not
      # block the VM or turn into a timer expiration.
      # @rbs m: Wardite::Memory
      # @rbs video: bool
      def pump(m, video = true)
        deferred = @frame_pending
        if IO.select([@reader], nil, nil, 0.0)
          @buffer << @reader.readpartial(65536)
        elsif !deferred || !video
          return false
        end
        delivered = false
        input_ready = false
        while @buffer.bytesize >= 5
          length = @buffer.byteslice(1, 4).to_s.unpack1("V")
          raise "oversized device packet" if length > 1048576
          break if @buffer.bytesize < 5 + length
          tag = @buffer.getbyte(0)
          body = @buffer.byteslice(5, length).to_s
          @buffer = @buffer.byteslice(5 + length, @buffer.bytesize).to_s
          case tag
          when 71 # G, read-only host memory statistics
            report_memory(body) if body.bytesize == 4
          when 80 # P, one outstanding request for the current framebuffer
            @frame_pending = true
          when 75 # K, packed kwinput events
            if body.bytesize % 12 == 0 && @input.bytesize + body.bytesize <= 4096 * 12
              @input << body
              raise_irq(m, 5)
              input_ready = true
            end
          when 78 # N
            if @network.size < 256
              @network << body
              raise_irq(m, 2)
            end
          when 86 # V
            @vsock << body
            raise_irq(m, 6)
          when 81 # Q, request a restartable kernel snapshot
            if @snapshot_id.empty? && body.bytesize == 4
              @snapshot_id = body
              # Let Linux consume earlier packets before asking it to park.
              # Otherwise another snapshot can repeatedly beat the IRQ
              # that completes a command's shutdown handshake.
              @snapshot_deferred = !@vsock.empty?
              raise_irq(m, 8) unless @snapshot_deferred
            else
              send_frame("T", body + "snapshot already pending")
            end
          when 66 # B
            complete(m, body)
          else
            raise "unknown device packet"
          end
          delivered = true
        end
        # Let the kernel handle a new input IRQ before copying a full screen.
        # Defer at most once so a stream of pointer events cannot starve video.
        if video && @frame_pending && (deferred || !input_ready)
          @frame_pending = false
          send_pixels(m)
          delivered = true
        end
        delivered
      end

      # A scheduling boundary can pick up input between two clock reads.
      # Leave any frame request pending for the clock or idle poll. In
      # particular, do not copy pixels on the path to a task switch.
      # @rbs m: Wardite::Memory
      def scheduling_point(m)
        pump(m, false) if @pixels != 0
      end
    end
  end
end
