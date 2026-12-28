# frozen_string_literal: true

require "socket"
require "shellwords"
require "open3"
require "fileutils"

module Wardite
  module Unkernel
    # Each native device exchanges frames with us on one private socket.
    class Helper
      ROOT = File.expand_path("../../..", __dir__)

      def local_executable(name, dependency)
        source = File.join(ROOT, "native", "#{name}.c")
        executable = File.join(ROOT, "build", name)
        unless File.executable?(executable) && (!File.exist?(source) || File.mtime(executable) >= File.mtime(source))
          flags, status = Open3.capture2("pkg-config", "--cflags", "--libs", dependency)
          raise "missing #{dependency} for #{name}" unless status.success?
          FileUtils.mkdir_p(File.dirname(executable))
          tmp = "#{executable}.#{Process.pid}"
          begin
            ok = system(ENV.fetch("CC", "cc"), "-O2", "-Wall", source, *Shellwords.split(flags), "-o", tmp)
            raise "failed to compile #{name}" unless ok
            File.rename(tmp, executable)
          ensure
            FileUtils.rm_f(tmp)
          end
        end

        executable
      end
      private :local_executable

      def initialize(name, dependency, *args, executable: nil, &receive)
        if executable.nil?
          executable = local_executable(name, dependency)
        else
          # An embedded controller may have no native sources or writable
          # build directory. Only run the helper selected by the caller.
          executable = File.expand_path(executable)
          unless File.file?(executable) && File.executable?(executable)
            raise ArgumentError, "expected an executable #{name} at #{executable}"
          end
        end
        @socket, child = UNIXSocket.pair
        # A single string would be split or evaluated by the shell when
        # there are no arguments and the install path contains spaces.
        @pid = Process.spawn([executable, name], *args, in: child)
        child.close
        if name == "kwnet" && (args.first == "--restricted" || args.include?("--forward"))
          wait_for_network(args.first == "--restricted")
        end
        @receiver = Thread.new do
          while (head = @socket.read(2))
            size = head.unpack1("n")
            packet = @socket.read(size)
            break unless packet&.bytesize == size
            receive.call(packet)
          end
        rescue IOError, Errno::ECONNRESET
          # Closing the session interrupts read.
        end
      rescue StandardError
        child&.close
        @socket&.close
        if @pid
          begin
            Process.kill("TERM", @pid)
          rescue Errno::ESRCH
            # Already exited.
          end
          Process.wait(@pid)
        end
        raise
      end

      def setup_word(deadline)
        reply = +"".b
        while reply.bytesize < 2
          left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise IOError, "kwnet setup timed out" unless left > 0 && IO.select([@socket], nil, nil, left)
          reply << @socket.readpartial(2 - reply.bytesize)
        end
        reply
      rescue EOFError
        raise IOError, "kwnet closed before completing network setup"
      end

      def wait_for_network(restricted)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
        port = setup_word(deadline).unpack1("n")
        raise IOError, "cannot bind TCP port 127.0.0.1:#{port}" unless port.zero?
        # Even an empty policy needs a positive acknowledgement. An older
        # helper's successful TCP bind alone is insufficient.
        if restricted && setup_word(deadline) != "R1"
          raise IOError, "kwnet did not confirm restricted mode"
        end
      end
      private :setup_word, :wait_for_network

      def write(bytes)
        raise ArgumentError, "oversized packet" if bytes.bytesize > 65535
        @socket.write([bytes.bytesize].pack("n") + bytes)
      end

      def write_image(mode, bytes, row = 0, count = mode[1], present = true)
        @socket.write([*mode.take(3), row, count, present ? 1 : 0].pack("V6"), bytes)
      end

      def close
        @socket.close
        @receiver.join
        status = Process.wait2(@pid).last
        warn "device helper failed: #{status}" unless status.success?
      end
    end
  end
end
