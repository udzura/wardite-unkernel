# frozen_string_literal: true

module Wardite
  module Unkernel
    Result = Struct.new(:stdout, :stderr, :exitstatus, :termsig) do
      def success? = exitstatus == 0
    end

    # One kwtty PIPES session per invocation. In particular, no terminal
    # escape sequences or shell quoting are involved in the result.
    class Tty
      PORT = 1022
      MAX_WRITE = 4096
      attr_reader :events

      def initialize(argv, input, user)
        raise ArgumentError, "expected a command" if argv.empty? || argv.first.empty?
        options = [1, 0, 0, 0, 0].pack("v5")
        options << option(5, "") << option(7, user)
        argv.each { |arg| options << option(3, arg) }
        @request = frame(1, options)
        @input = input
        @buffer = +"".b
        @result = Result.new(+"".b, +"".b)
        @events = Queue.new
      end

      # An inherited command keeps its guest pipes open without replaying
      # input or sending a second copy of its output to the original client.
      class Drain
        def feed(_bytes) = "".b
        def close(_reason) = nil
        def input_sent? = true
      end

      def input_sent? = @input.nil?
      def open = @request

      def feed(bytes)
        outgoing = +"".b
        @buffer << bytes
        while @buffer.bytesize >= 4
          type, flags, n = @buffer.unpack("CCv")
          break if @buffer.bytesize < n + 4
          payload = @buffer.byteslice(4, n)
          @buffer = @buffer.byteslice(4 + n..)
          case type
          when 1
            raise IOError, "duplicate kwtty OPENED" unless @input
            version, features = payload.unpack("vV")
            raise IOError, "guest lacks kwtty pipes" unless version == 1 && features && (features & 1) == 1
            # Match kwtty's OPEN/OPENED handshake and maximum DATA size.
            0.step(@input.bytesize - 1, MAX_WRITE) do |pos|
              outgoing << frame(2, @input.byteslice(pos, MAX_WRITE))
            end
            outgoing << frame(7, "")
            @input = nil
          when 2 then @result.stdout << payload
          when 8 then @result.stderr << payload
          when 4
            how, code = payload.unpack("CC")
            raise IOError, "bad kwtty exit" unless code
            how.zero? ? @result.exitstatus = code : @result.termsig = code
            @events << @result
          when 5 then @events << IOError.new("kwtty: #{payload}")
          else
            raise IOError, "unknown critical kwtty frame" if flags.odd?
          end
        end
        outgoing
      end

      def close(reason)
        @events << reason
      end

      private

      def option(tag, value)
        raise ArgumentError, "invalid kwtty option" if value.include?("\0") || value.bytesize > 65_535
        [tag | 128, value.bytesize].pack("Cv") + value.b
      end

      def frame(type, payload)
        raise ArgumentError, "oversized kwtty frame" if payload.bytesize > 65_535
        [type, 1, payload.bytesize].pack("CCv") + payload.b
      end
    end
  end
end
