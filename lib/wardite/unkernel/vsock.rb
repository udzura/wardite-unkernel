# frozen_string_literal: true

module Wardite
  module Unkernel
    # Stream transport for kwvsock. Each service consumes its input before
    # returning, so fwd_cnt can be advanced without buffering another window.
    class Vsock
      class InFlight < IOError; end

      HEADER = "Q<Q<V3v2V3"
      WINDOW = 256 * 1024
      MASK = 0xffff_ffff
      REQUEST, RESPONSE, RESET, SHUTDOWN, DATA, CREDIT, QUERY = (1..7).to_a

      class Stream
        attr_reader :local, :remote
        attr_accessor :service, :window, :forwarded
        attr_accessor :sent, :consumed, :advertised, :pending, :connected, :pending_limit

        def initialize(local, remote, service)
          @local, @remote, @service = local, remote, service
          @sent = @consumed = @advertised = @window = @forwarded = 0
          @pending = +"".b
          @connected = false
        end

        def counters
          {"sent" => sent, "consumed" => consumed, "advertised" => advertised}
        end

        def resume(state)
          @sent = state.fetch("sent")
          @consumed = state.fetch("consumed")
          @advertised = state.fetch("advertised")
          @connected = true
        end
      end

      # A streaming service must not block the device pump on host I/O.
      # Grant guest credit only as the worker drains its input. Block the
      # worker (never the pump) when the guest cannot take another chunk.
      class Pipe
        def initialize(lock, stream, &send_data)
          @lock, @stream, @send_data = lock, stream, send_data
          @writable = ConditionVariable.new
          @chunks = Queue.new
          @queued = 0
        end

        # These callbacks run under the transport lock.
        def feed(bytes)
          return true if bytes.empty?
          return false if @chunks.closed? || @queued + bytes.bytesize > WINDOW
          @queued += bytes.bytesize
          @chunks << bytes
        end

        def end_input = @chunks.close
        def writable = @writable.signal

        def close(_reason)
          @closed = true
          @chunks.close
          @writable.signal
          @on_close&.call
        end

        # Service-thread interface. An input half-close still permits replies.
        def on_close(&action)
          @lock.synchronize do
            @on_close = action
            action.call if @closed
          end
        end

        def readpartial(limit)
          chunk = @rest || @chunks.pop
          @lock.synchronize do
            raise EOFError if @closed || !chunk
            @rest = chunk.bytesize > limit ? chunk.byteslice(limit..) : nil
            chunk = chunk.byteslice(0, limit) if @rest
            @queued -= chunk.bytesize
            @send_data.call(:credit, chunk.bytesize)
            chunk
          end
        end

        def write(bytes)
          @lock.synchronize do
            @writable.wait(@lock) until @closed || @stream.pending.empty?
            raise IOError, "closed vsock stream" if @closed
            @send_data.call(:write, bytes)
            bytes.bytesize
          end
        end

        def close_write
          @lock.synchronize do
            @writable.wait(@lock) until @closed || @stream.pending.empty?
            @send_data.call(:write, nil) unless @closed
          end
        end
      end

      def initialize(cid, max, &send_packet)
        raise "unsupported kwvsock configuration" unless cid == 3 && max > 44
        @payload = [max - 44, 16_384].min
        @send_packet = send_packet
        @next_port = 49152
        @packets = 0
        @streams = {}
        @listeners = {}
        @lock = Mutex.new
        @closed = false
      end

      def listen(port, pending_limit: nil, &factory)
        @lock.synchronize do
          @listeners[port] = lambda do |stream|
            stream.pending_limit = pending_limit
            factory.call
          end
        end
      end

      # The writer may run on a service thread after feed returns. Never
      # call it inline from a service callback (which holds the vsock lock).
      def listen_async(port, &factory)
        @lock.synchronize do
          @listeners[port] = -> (stream) { factory.call(-> (bytes) { write(stream, bytes) }) }
        end
      end

      def listen_pipe(port, &factory)
        @lock.synchronize do
          @listeners[port] = lambda do |stream|
            pipe = Pipe.new(@lock, stream) do |op, value|
              if op == :credit
                stream.consumed = (stream.consumed + value) & MASK
                emit(stream, CREDIT) if ((stream.consumed - stream.advertised) & MASK) >= WINDOW / 2
              elsif value
                stream.pending << value
                flush(stream)
              else
                emit(stream, SHUTDOWN, "".b, 3)
              end
            end
            factory.call(pipe) == false ? nil : pipe
          end
        end
      end

      def unlisten(port)
        @lock.synchronize do
          @listeners.delete(port)
          @streams.delete_if do |_, stream|
            next false unless stream.local == port
            emit(stream, RESET)
            stream.service.close(:closed)
            true
          end
        end
      end

      # Both ends count host-to-guest packets from zero at each boot.
      # Reject a cut with data still in the writer queue, pipe or IRQ queue.
      def snapshot_commands(received)
        @lock.synchronize do
          raise InFlight, "vsock I/O in flight, retry snapshot" unless received == @packets
          @streams.values.filter_map do |stream|
            next unless stream.remote == Tty::PORT && stream.local >= 49152
            unless stream.connected && stream.pending.empty? && stream.service.input_sent?
              raise IOError, "command input in flight, retry snapshot"
            end
            stream.counters.merge("local" => stream.local)
          end
        end
      end

      def restore_commands(commands)
        @lock.synchronize do
          commands.each do |state|
            local = state.fetch("local")
            stream = Stream.new(local, Tty::PORT, Tty::Drain.new)
            stream.resume(state)
            @streams[[local, Tty::PORT]] = stream
            @next_port = [@next_port, local + 1].max
          end
        end
      end

      def snapshot_service(port)
        @lock.synchronize do
          matches = @streams.values.select { |stream| stream.local == port }
          stream = matches.first
          unless matches.size == 1 && stream.connected && stream.pending.empty?
            raise IOError, "shared service not ready for snapshot"
          end
          stream.counters.merge("remote" => stream.remote, "service" => stream.service.snapshot)
        end
      end

      def restore_service(port, state)
        @lock.synchronize do
          remote = state.fetch("remote")
          stream = Stream.new(port, remote, nil)
          stream.service = @listeners.fetch(port).call(stream)
          stream.resume(state)
          stream.service.restore(state.fetch("service"))
          @streams[[port, remote]] = stream
        end
      end

      def connect(port, service)
        @lock.synchronize do
          raise IOError, "guest has exited" if @closed
          stream = Stream.new(@next_port, port, service)
          @next_port += 1
          @streams[[stream.local, port]] = stream
          emit(stream, REQUEST)
          stream
        end
      end

      def cancel(stream)
        @lock.synchronize do
          emit(stream, RESET) if @streams.delete([stream.local, stream.remote])
        end
      end

      def close
        @lock.synchronize do
          @closed = true
          @streams.each_value { |stream| stream.service.close(:exit) }
          @streams.clear
        end
      end

      def receive(packet)
        raise IOError, "short vsock header" if packet.bytesize < 44
        source, dest, remote, local, length, type, op, flags, window, forwarded = packet.unpack(HEADER)
        return unless source == 3 && dest == 2 && type == 1 && length == packet.bytesize - 44

        @lock.synchronize do
          key = [local, remote]
          stream = @streams[key]
          if !stream && op == REQUEST && @listeners[local] && @streams.size < 64
            @streams[key] = stream = Stream.new(local, remote, nil)
            stream.service = @listeners.fetch(local).call(stream)
            unless stream.service
              @streams.delete(key)
              emit(stream, RESET)
              return
            end
            stream.window, stream.forwarded = window, forwarded
            stream.connected = true
            emit(stream, RESPONSE)
            return
          end
          unless stream
            emit(Stream.new(local, remote, nil), RESET) unless op == RESET
            return
          end
          case op
          when RESET, SHUTDOWN
            return if op == SHUTDOWN && flags.zero?
            if op == SHUTDOWN && flags == 2 && stream.service.is_a?(Pipe)
              stream.service.end_input
              return
            end
            @streams.delete(key)
            emit(stream, RESET) if op == SHUTDOWN
            stream.service.close(stream.connected ? :closed : :refused)
            return
          when RESPONSE
            return if stream.connected
            stream.connected = true
            stream.pending << stream.service.open
          when DATA
            raise IOError, "vsock data before connect" unless stream.connected
            if stream.service.is_a?(Pipe)
              return reset(key, stream) unless stream.service.feed(packet.byteslice(44..))
            else
              stream.pending << stream.service.feed(packet.byteslice(44..))
              return reset(key, stream) if stream.pending_limit && stream.pending.bytesize > stream.pending_limit
              stream.consumed = (stream.consumed + length) & MASK
            end
          when QUERY, CREDIT
            # Every packet carries the peer's current window.
          else
            return reset(key, stream)
          end
          stream.window, stream.forwarded = window, forwarded
          flush(stream)
          # Every response piggybacks the consumed count. A separate IRQ
          # for each small read can delay kwtty while it drains the pipes.
          unreported = (stream.consumed - stream.advertised) & MASK
          threshold = [WINDOW, window.zero? ? WINDOW : window].min / 2
          emit(stream, CREDIT) if op == QUERY || unreported > threshold
        end
      end

      private

      def reset(key, stream)
        emit(stream, RESET)
        @streams.delete(key)
        stream.service.close(:closed)
      end

      def write(stream, bytes)
        @lock.synchronize do
          # The guest may already have reused the same pair of ports.
          return false unless @streams[[stream.local, stream.remote]].equal?(stream)
          stream.pending << bytes
          flush(stream)
          true
        end
      end

      def flush(stream)
        available = stream.window - ((stream.sent - stream.forwarded) & MASK)
        while available > 0 && !stream.pending.empty?
          chunk = stream.pending.slice!(0, [available, @payload].min)
          emit(stream, DATA, chunk)
          stream.sent = (stream.sent + chunk.bytesize) & MASK
          available -= chunk.bytesize
        end
        stream.service.writable if stream.pending.empty? && stream.service.is_a?(Pipe)
      end

      def emit(stream, op, bytes = "".b, flags = 0)
        stream.advertised = stream.consumed
        header = [2, 3, stream.local, stream.remote, bytes.bytesize, 1, op, flags, WINDOW, stream.consumed]
        @send_packet.call(header.pack(HEADER) + bytes)
        @packets = (@packets + 1) & MASK
      end
    end
  end
end
