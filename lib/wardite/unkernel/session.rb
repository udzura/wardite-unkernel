# frozen_string_literal: true

require "timeout"
require "io/nonblock"
require_relative "disk"
require_relative "tty"
require_relative "vsock"

module Wardite
  module Unkernel
    class Session
      ROOT = File.expand_path("../../..", __dir__)

      attr_reader :display

      def initialize(guest: "alpine", runtime: "spinel", console: false, data: nil, share: nil, net: false,
                     share_target: "/mnt/host", forwards: {}, kwnet_path: nil,
                     display: false, pointer: :auto, host_cursor: false,
                     kwemu_jit: false, xkb_cache: false, commands: false,
                     timeout: 600, log: File::NULL, host_command: nil, console_io: nil)
        raise ArgumentError, "unknown guest" unless %w[base alpine].include?(guest)
        raise ArgumentError, "unknown runtime" unless %w[spinel cruby yjit].include?(runtime)
        raise ArgumentError, "XKB cache requires Alpine" if xkb_cache && guest != "alpine"
        @xkb_cache = xkb_cache
        raise ArgumentError, "unknown pointer mode" unless %i[auto relative absolute both].include?(pointer)
        raise ArgumentError, "pointer mode requires a display" if !display && pointer != :auto
        @pointer = pointer
        if host_cursor && !(guest == "alpine" && display && commands && %i[auto absolute].include?(pointer))
          raise ArgumentError, "host cursor requires Alpine, display, kwtty and auto or absolute input"
        end
        @host_cursor = host_cursor
        @kwemu_jit = kwemu_jit
        @data = data
        @share = share
        if share
          unless share_target.is_a?(String) && share_target.start_with?("/") &&
                 !share_target.include?("\0") && (share_target.split("/", -1).drop(1) & ["", ".", ".."]).empty?
            raise ArgumentError, "expected an absolute guest share directory"
          end
        end
        @share_target = share_target
        @net = net
        @kwnet_path = kwnet_path
        unless forwards.is_a?(Hash) && forwards.all? { |host, guest_port|
          [host, guest_port].all? { |port| port.is_a?(Integer) && port.between?(1, 65_535) }
        }
          raise ArgumentError, "expected TCP port mappings from host to guest"
        end
        raise ArgumentError, "TCP forwarding requires networking" if !net && !forwards.empty?
        @forwards = forwards.dup
        @show_display = display
        @console = console || !console_io.nil?
        @console_io = console_io
        @commands = commands
        @timeout = timeout
        @log = log
        @ready = Queue.new
        if host_command
          raise ArgumentError, "expected a host argument vector" unless host_command.is_a?(Array) && !host_command.empty?
          @command = host_command.dup
        else
          @command = [File.join(ROOT, "run"), "--runtime", runtime, guest]
          @command << "--kwemu-jit" if kwemu_jit
          @command << "--console" if @console
        end
      end

      def start
        if @share
          require_relative "nine_p"
          @root = File.open(@share, File::RDONLY | File::NONBLOCK | File::NOFOLLOW)
          raise ArgumentError, "expected a share directory" unless @root.stat.directory?
        end
        @thread = Thread.new { run }
        unless @ready.pop(timeout: @timeout)
          stop unless @ready.closed?
          @thread.value
          raise IOError, "guest failed to reach the shell with kwvsock"
        end
        if @host_cursor
          script = File.read(File.join(ROOT, "guest/enable-host-cursor.sh"))
          result = exec("/bin/sh", "-ec", script, user: "0")
          raise IOError, "host cursor setup failed: #{result.stderr}" unless result.success?
          warn "[host] using SDL cursor for Xorg" if @console
        end
        if @xkb_cache
          script = File.read(File.join(ROOT, "guest/enable-xkb-cache.sh"))
          wrapper = File.binread(File.join(ROOT, "guest/xkbcomp"))
          result = exec("/bin/sh", "-ec", script, stdin: wrapper, user: "0")
          raise IOError, "XKB cache setup failed: #{result.stderr}" unless result.success?
          warn "[host] enabled XKB cache for Xorg :0" if @console
        end
        if @root
          unless @share_target == "/mnt/host"
            mkdir = exec("mkdir", "-p", @share_target, user: "0")
            raise IOError, "creating guest share directory: #{mkdir.stderr}" unless mkdir.success?
          end
          result = exec("/usr/bin/kwbox", "9p", "host", @share_target, "ro", user: "0")
          raise IOError, "9p mount failed: #{result.stderr}" unless result.success?
          warn "[host] mounted #{@share_target} read-only" if @console
        end
        self
      rescue StandardError
        stop
        @root&.close
        raise
      end

      def alive?
        @thread && @thread.alive?
      end

      def wait
        @thread.value
      end

      def exec(*argv, stdin: "", user: "", timeout: @timeout)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        loop do
          tty = Tty.new(argv, stdin, user)
          stream = @vsock.connect(Tty::PORT, tty)
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          event = tty.events.pop(timeout: [remaining, 0].max)
          case event
          when Result then return event
          when Exception then raise event
          when :refused
            # kwvsock registers before init starts the kwtty listener.
            if remaining > 0
              sleep 0.1
              next
            end
          when :closed, :exit then raise EOFError, "kwtty disconnected"
          end
          @vsock.cancel(stream)
          raise Timeout::Error, "guest command timed out"
        end
      end

      def shutdown
        return unless @thread
        if @thread.alive?
          begin
            exec("/bin/sh", "-c", "sync; poweroff -f", user: "0", timeout: 60)
          rescue EOFError
            # Poweroff closes the stream before kwtty can send EXIT.
          end
        end
        raise Timeout::Error, "guest shutdown timed out" unless @thread.join(30)
        raise IOError, "guest exited with an error" unless @thread.value == 0
      ensure
        stop
        @thread = nil
      end

      def stop
        return unless @thread&.alive?
        @thread.kill
        @thread.join
      end

      def run
        @in, send_io = IO.pipe
        recv_io, @out = IO.pipe
        # Spinel uses stdio on inherited descriptors. A large request can
        # otherwise stop at the pipe capacity and leave a partial frame.
        send_io.nonblock = false
        recv_io.nonblock = false
        features = []
        if @net
          require_relative "helper"
          require_relative "kwnet"
          features << "net"
          args = @net == :loopback ? ["--loopback"] : []
          @forwards.each { |host, guest| args.push("--forward", host.to_s, guest.to_s) }
          @network = Helper.new("kwnet", "slirp >= 4.9", *args, executable: @kwnet_path) do |frame|
            deliver("N", frame) if @replies && @replies.size < 256
          end
        end
        features << "display" if @show_display
        features << "disk" if @data
        features << "vsock" if @commands
        env = { "WARDITE_UNKERNEL_DEVICES" => features.join(","),
                "WARDITE_UNKERNEL_EXEC" => @commands ? "1" : nil }
        # Custom hosts implement the same two device pipes as ./run. Keep
        # terminal bytes separate from diagnostics and the vsock channel.
        env["WARDITE_KWEMU_JIT"] = "1" if @kwemu_jit
        io = if @console_io
          { in: @console_io, out: @console_io, err: @log }
        elsif @commands && !@console
          { in: File::NULL, out: @log, err: [:child, :out] }
        else
          {}
        end
        pid = Process.spawn(env, *@command, 3 => recv_io, 4 => send_io, **io)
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
          raise "bad device header" unless length && length <= 4 << 20
          body = @in.read(length)
          raise "short device packet" unless body&.bytesize == length
          handle(tag, body)
        end
        _, status = Process.wait2(pid)
        pid = nil
        status.exitstatus || 128 + status.termsig
      ensure
        @ready.close
        @network&.close
        @display&.close
        @vsock&.close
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
        @root&.close
      end

      def deliver(tag, bytes)
        @replies << tag + [bytes.bytesize].pack("V") + bytes
      end

      def handle(tag, body)
        case tag
        when "I"
          @disk = Disk.new(@data, body) if @data
          if @show_display
            require_relative "display"
            @display = Display.new(pointer: @pointer) { |type, bytes| deliver(type, bytes) }
          end
          @out.write([@disk ? @disk.size : 0].pack("Q<"))
        when "A" then @display.attach(body)
        when "M" then @display.mask = body.unpack1("V")
        when "F" then @display.show(body)
        when "D" then @display.show(body, delta: true)
        when "N"
          Kwnet.transmit(body) { |frame| @network.write(frame) }
        when "S"
          @vsock = Vsock.new(*body.unpack("V2")) { |packet| deliver("V", packet) }
          @vsock.listen(NineP::PORT) { NineP.new(@root) } if @root
        when "R"
          raise IOError, "kwvsock unavailable" unless @vsock
          @ready << true
        when "V"
          @vsock.receive(body)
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
