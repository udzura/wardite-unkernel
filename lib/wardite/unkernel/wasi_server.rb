# frozen_string_literal: true

require "io/nonblock"
require "rbconfig"
require_relative "kwwasi"
require_relative "wasi_limits"

module Wardite
  module Unkernel
    module WasiLimits
      def self.check(wasm)
        io = StringIO.new(wasm)
        raise KwWasi::ProtocolError, "invalid WebAssembly" unless io.read(8) == "\0asm\1\0\0\0"
        until io.eof?
          id = io.getbyte
          size = u32(io)
          stop = io.pos + size
          raise KwWasi::ProtocolError, "truncated section" if stop > wasm.bytesize
          case id
          when 4, 5
            count = u32(io)
            raise KwWasi::ProtocolError, "multiple tables or memories" if count > 1
            if count == 1
              if id == 4 && ![0x70, 0x6f].include?(io.getbyte)
                raise KwWasi::ProtocolError, "unsupported table type"
              end
              max = id == 4 ? TABLE : PAGES
              raise KwWasi::ProtocolError, "unsupported limits" if u32(io) > 1 || u32(io) > max
            end
          when 8
            # Set growth limits before the first instruction runs.
            raise KwWasi::ProtocolError, "use an exported _start instead of a start section"
          end
          raise KwWasi::ProtocolError, "invalid section" if io.pos > stop
          io.pos = stop
        end
      end

      def self.u32(io)
        value = 0
        5.times do |index|
          byte = io.getbyte
          break unless byte && (index < 4 || byte < 16)
          value |= (byte & 127) << (7 * index)
          return value if byte < 128
        end
        raise KwWasi::ProtocolError, "invalid section length"
      end
    end

    class WasiServer
      MAX_WORKERS = 4

      class Busy
        def feed(_bytes)
          return "".b if @rejected
          @rejected = true
          message = "kwwasi: worker limit reached"
          [KwWasi::EXIT, 4 + message.bytesize, 126].pack("V3") + message
        end

        def close(_reason) = nil
      end

      attr_reader :cache

      def initialize(vsock, command, cache: false)
        if cache
          require_relative "wasi_cache"
          @cache = WasiCache.new
        end
        @threads = []
        @command = command
        vsock.listen_async(KwWasi::PORT) { |writer| connect(writer) }
      end

      def memory_stats
        {cache: @cache&.memory_stats}
      end

      # Vsock serializes connects. Join only after Vsock#close has cancelled
      # all children and released its lock, so a last write cannot deadlock.
      def connect(writer)
        @threads.reject! { |thread| !thread.alive? }
        return Busy.new if @threads.size >= MAX_WORKERS
        worker = Worker.new(@command, @cache)
        link = KwWasi.new(writer, cache: @cache) { worker.cancel }
        @threads << Thread.new do
          link.serve do |start, wasm, received|
            WasiLimits.check(wasm)
            worker.run(link, start, wasm, received)
          end
        end
        link
      end

      def join
        @threads.each(&:join)
      ensure
        @cache&.close
      end

      # stdin/stdout are private binary pipes. The worker only sees validated
      # START fields, module bytes and one Linux reply per WASI request.
      class Worker
        def initialize(command, cache = nil)
          @cache = cache
          @command = command
          @lock = Mutex.new
          @cancelled = false
        end

        def cancel
          @lock.synchronize do
            @cancelled = true
            Process.kill("KILL", @pid) if @pid
          rescue Errno::ESRCH
            # The child has already exited.
          end
        end

        def run(link, start, wasm, received)
          input, send_io = IO.pipe
          recv_io, output = IO.pipe
          input.nonblock = output.nonblock = false
          env = {"SPINEL_WORKERS" => "2", "WARDITE_MIR_WORKERS" => "1",
                 "PATH" => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin"}
          env["WARDITE_UNKERNEL_WASI_CACHE"] = @cache.directory if @cache
          pid = Process.spawn(env, [@command.first, @command.first], *@command.drop(1),
                              in: input, out: output, err: File::NULL, unsetenv_others: true,
                              close_others: true, rlimit_cpu: [60, 61])
          @lock.synchronize do
            raise EOFError if @cancelled
            @pid = pid
          end
          input.close
          output.close
          send_io.write([start.bytesize, wasm.bytesize, received].pack("V2Q<"), start, wasm)
          loop do
            head = recv_io.read(8)
            return [126, "kwwasi: worker exited"] unless head&.bytesize == 8
            op, length = head.unpack("V2")
            raise KwWasi::ProtocolError, "bad worker frame" if length > KwWasi::MAX_FRAME
            payload = recv_io.read(length)
            raise KwWasi::ProtocolError, "short worker frame" unless payload&.bytesize == length
            # Private worker notification. Never forward it to the guest.
            if op.zero? && length.zero? && @cache
              @cache.mir_hit
              next
            end
            if op == KwWasi::EXIT && length >= 4
              return [payload.unpack1("V"), payload.byteslice(4..)]
            end
            raise KwWasi::ProtocolError, "bad worker request" unless op.between?(16, 44)
            reply = link.exchange(op, payload)
            send_io.write([reply.bytesize].pack("V"), reply)
          end
        rescue SystemCallError
          [126, "kwwasi: worker unavailable"]
        ensure
          [input, send_io, recv_io, output].each { |io| io&.close }
          if pid
            # No other thread waits for the process. Stop publishing the PID
            # before wait releases it for reuse, even on a protocol error.
            @lock.synchronize { @pid = nil }
            begin
              Process.kill("KILL", pid)
            rescue Errno::ESRCH
            end
            Process.wait(pid)
            @cache&.trim
          end
        end
      end
    end
  end
end
