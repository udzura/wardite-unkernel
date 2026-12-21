# frozen_string_literal: true

require "io/nonblock"
require_relative "disk"

module Wardite
  module Unkernel
    class Session
      ROOT = File.expand_path("../../..", __dir__)

      def initialize(guest: "alpine", runtime: "spinel", console: false, data: nil)
        raise ArgumentError, "unknown guest" unless %w[base alpine].include?(guest)
        raise ArgumentError, "unknown runtime" unless %w[spinel cruby yjit].include?(runtime)
        @data = data
        @command = [File.join(ROOT, "run"), "--runtime", runtime, guest]
        @command << "--console" if console
      end

      def run
        @in, send_io = IO.pipe
        recv_io, @out = IO.pipe
        # Spinel uses stdio on inherited descriptors. A large request can
        # otherwise stop at the pipe capacity and leave a partial frame.
        send_io.nonblock = false
        recv_io.nonblock = false
        env = { "WARDITE_UNKERNEL_DEVICES" => "disk" }
        pid = Process.spawn(env, *@command, 3 => recv_io, 4 => send_io)
        recv_io.close
        send_io.close
        # A reader and a writer keep large simultaneous reads and writes
        # from deadlocking when both pipes fill up.
        @replies = Queue.new
        writer = Thread.new do
          while (packet = @replies.pop)
            @out.write(packet)
          end
        rescue Errno::EPIPE, IOError
          @in.close
        end
        while (head = @in.read(5))
          tag, length = head.unpack("aV")
          raise "bad device header" unless length && length <= 1 << 20
          body = @in.read(length)
          raise "short device packet" unless body&.bytesize == length
          handle(tag, body)
        end
        _, status = Process.wait2(pid)
        pid = nil
        status.exitstatus || 128 + status.termsig
      ensure
        @replies&.close
        if pid
          begin
            Process.kill("TERM", pid)
          rescue Errno::ESRCH
            # The child already exited.
          end
          Process.wait(pid)
        end
        [@in, @out, recv_io, send_io].each { |io| io&.close }
        writer&.join
        @disk&.close
      end

      def deliver(tag, bytes)
        @replies << tag + [bytes.bytesize].pack("V") + bytes
      end

      def handle(tag, body)
        case tag
        when "I"
          @disk = Disk.new(@data, body)
          @out.write([@disk.size].pack("Q<"))
        when "B"
          begin
            result = "\x00".b + @disk.request(body.byteslice(4..))
          rescue IOError, SystemCallError => e
            warn "kwdata: #{e.message}"
            result = "\x01".b
          end
          deliver("B", body.byteslice(0, 4) + result)
        else
          raise "unknown device message"
        end
      end
    end
  end
end
