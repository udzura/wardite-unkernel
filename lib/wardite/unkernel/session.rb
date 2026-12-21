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
        [@in, @out, recv_io, send_io, @disk].each { |io| io&.close }
        if pid
          Process.kill("TERM", pid) rescue nil
          Process.wait(pid)
        end
      end

      def handle(tag, body)
        case tag
        when "I"
          @disk = Disk.new(@data, body)
          @out.write([@disk.size].pack("Q<"))
        when "B"
          begin
            result = @disk.request(body)
          rescue IOError, SystemCallError => e
            warn "kwdata: #{e.message}"
            return @out.write("N")
          end
          @out.write("Y" + result)
        else
          raise "unknown device message"
        end
      end
    end
  end
end
