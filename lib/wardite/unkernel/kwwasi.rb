# frozen_string_literal: true

require "securerandom"
require "stringio"

module Wardite
  module Unkernel
    # One connection to guest/src/kwwasi.c (unkernel 8c60aa6, protocol 3).
    # Only feed and close run under the vsock lock. The service thread
    # consumes complete frames and issues at most one file request at a time.
    class KwWasi
      PORT = 1021
      START, REPLY, EXIT, MODULE, DATA, END_FRAME = 1, 2, 3, 4, 5, 6
      CHUNK = 256 << 10
      MAX_MODULE = 32 << 20
      MAX_FRAME = 2 << 20
      class ProtocolError < IOError; end

      attr_reader :transfer_hit

      def initialize(writer, cache: nil, &on_close)
        @cache = cache
        @on_close = on_close
        @writer = writer
        @lock = Mutex.new
        @ready = ConditionVariable.new
        @buffer = +"".b
        @closed = false
      end

      def feed(bytes)
        @lock.synchronize do
          return "".b if @closed
          if @buffer.bytesize + bytes.bytesize > MAX_MODULE + MAX_FRAME
            cancel
            return frame(EXIT, [126].pack("V") + "kwwasi: receive buffer full")
          end
          @buffer << bytes
          @ready.signal
        end
        "".b
      end

      def close(_reason)
        @lock.synchronize { cancel }
      end

      def serve
        @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
        op, start = read_frame(MAX_FRAME)
        raise ProtocolError, "expected START" unless op == START
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        size = validate_start(start)
        identity = start.byteslice(16, 48)
        wasm = @cache&.fetch(identity)
        @transfer_hit = !wasm.nil?
        send_frame(MODULE, [wasm ? 0 : 1].pack("V") + SecureRandom.random_bytes(16))
        unless wasm
          wasm, final = receive_module(size)
          @cache&.remember(identity, final, wasm)
        end
        @deadline = nil
        status, message = yield(start, wasm, started)
        finish(status, message)
      rescue ProtocolError => e
        finish(126, "kwwasi: #{e.message}")
      rescue EOFError
        # Closing the guest process cancels a pending read.
      ensure
        close(:done)
      end

      def exchange(op, payload)
        send_frame(op, payload)
        type, reply = read_frame(MAX_FRAME)
        raise ProtocolError, "expected REPLY" unless type == REPLY && reply.bytesize >= 4
        reply
      end

      private

      def receive_module(size)
        wasm = +"".b
        while wasm.bytesize < size
          op, bytes = read_frame(CHUNK)
          unless op == DATA && !bytes.empty? && bytes.bytesize <= size - wasm.bytesize
            raise ProtocolError, "invalid module chunk"
          end
          wasm << bytes
        end
        op, identity = read_frame(48)
        raise ProtocolError, "expected END" unless op == END_FRAME && identity.bytesize == 48
        [wasm, identity]
      end

      def cancel
        return if @closed
        @on_close&.call
        @closed = true
        @buffer.clear
        @ready.signal
      end

      def finish(status, message)
        @writer.call(frame(EXIT, [status].pack("V") + message.b))
      end

      def frame(op, payload)
        [op, payload.bytesize].pack("V2") + payload
      end

      def send_frame(op, payload)
        raise EOFError unless @writer.call(frame(op, payload))
      end

      def read_frame(max)
        op, length = read_exactly(8).unpack("V2")
        raise ProtocolError, "oversized frame" if length > max
        [op, read_exactly(length)]
      end

      def read_exactly(length)
        @lock.synchronize do
          while !@closed && @buffer.bytesize < length
            remaining = @deadline && @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise ProtocolError, "upload timed out" if remaining && remaining <= 0
            @ready.wait(@lock, remaining)
          end
          raise EOFError if @closed
          @buffer.slice!(0, length)
        end
      end

      # The shipped interpreter preopens only fd 3 ("/"). Validate all
      # variable-length fields before passing the original bytes to a worker.
      def validate_start(bytes)
        raise ProtocolError, "short START" if bytes.bytesize < 80
        version, argc, envc, dirs, size = bytes.unpack("V4Q<")
        raise ProtocolError, "unsupported protocol version" unless version == 3
        raise ProtocolError, "invalid module size" unless size.between?(8, MAX_MODULE)
        raise ProtocolError, "invalid argument count" if argc.zero? || argc + envc > 65536
        input = StringIO.new(bytes)
        input.pos = 80 # header, module identity and two clocks
        (argc + envc).times do
          len = input.read(4)&.unpack1("V")
          unless len && len <= bytes.bytesize - input.pos && !input.read(len).include?("\0")
            raise ProtocolError, "invalid argument"
          end
        end
        unless dirs == 1 && input.read == [3, 1].pack("V2") + "/"
          raise ProtocolError, "invalid preopen"
        end
        size
      end
    end
  end
end
