# frozen_string_literal: true

require "timeout"
require "io/nonblock"
require_relative "disk"
require_relative "kwnet"
require_relative "tty"
require_relative "vsock"
require_relative "snapshot"
require_relative "memory_stats"

module Wardite
  module Unkernel
    class Session
      ROOT = File.expand_path("../../..", __dir__)

      attr_reader :display

      def initialize(guest: "alpine", runtime: "spinel", console: false, data: nil, share: nil, net: false,
                     share_target: "/mnt/host", forwards: {}, kwnet_path: nil,
                     net_backend: :slirp, guest_forwards: {}, network_relay: nil,
                     display: false, pointer: :auto, host_cursor: false,
                     kwemu_jit: false, xkb_cache: false, commands: false, idle_gc: false,
                     wasi: false, wasi_cache: false, wasi_profile: false, wasi_command: nil,
                     restore: nil, timeout: 600, log: File::NULL, host_command: nil, console_io: nil,
                     root_check: nil)
        raise ArgumentError, "unknown guest" unless %w[base alpine distro].include?(guest)
        if guest == "distro"
          unless host_command && commands && !display && root_check.respond_to?(:call)
            raise ArgumentError, "distro requires host_command, commands, root_check and no display"
          end
          # Device services are attached before the first kwtty round trip.
          # Keep them out of the checked boot path until they can be gated too.
          if share || net || wasi || data
            raise ArgumentError, "distro requires an isolated session without share, net, WASI or data"
          end
        elsif root_check
          raise ArgumentError, "root_check requires distro"
        end
        @root_check = root_check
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
        @idle_gc = idle_gc
        @guest = guest
        @snapshot_lock = Mutex.new
        @sequence = 0
        @memory_lock = Mutex.new
        @memory_sequence = 0
        @memory_requests = {}
        @restore = Snapshot.new(restore) if restore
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
        unless network_relay.nil?
          unless network_relay.is_a?(Hash) && net == true && commands && guest == "alpine" &&
                 net_backend == :slirp && guest_forwards == {}
            raise ArgumentError, "network_relay requires net: true and exclusive control of the Alpine backend"
          end
          require_relative "network_relay"
          saved = @restore ? @restore.services.fetch("network_relay") : {}
          @relay = NetworkRelay.new(saved, **network_relay)
          net_backend = @relay.backend
        end
        @network_args = Kwnet.arguments(net, net_backend, forwards, guest_forwards)
        @show_display = display
        @console = console || !console_io.nil?
        @console_io = console_io
        unless [true, false, nil, :transfer, :mir].include?(wasi_cache)
          raise ArgumentError, "expected wasi_cache: true, false, :transfer or :mir"
        end
        raise ArgumentError, "wasi_cache requires wasi: true" if wasi_cache && !wasi
        @wasi_cache = wasi_cache
        raise ArgumentError, "wasi_profile requires wasi: true" if wasi_profile && !wasi
        @wasi_profile = wasi_profile
        if wasi
          require_relative "wasi_server"
          if wasi_command
            unless wasi_command.is_a?(Array) && !wasi_command.empty? && wasi_command.all? { |arg| arg.is_a?(String) }
              raise ArgumentError, "expected a WASI worker argument vector"
            end
            @wasi_command = wasi_command.dup
          elsif host_command
            raise ArgumentError, "provide wasi_command: with a custom host"
          elsif runtime == "spinel"
            @wasi_command = [File.join(ROOT, "build/wardite-unkernel"), "--wasi-worker"]
          else
            @wasi_command = [File.join(ROOT, "run"), "--runtime", runtime, "--wasi-worker"]
          end
        elsif wasi_command
          raise ArgumentError, "wasi_command requires wasi: true"
        end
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
        if @restore
          raise ArgumentError, "snapshot device mismatch" unless @restore.devices == snapshot_devices
          raise Errno::EEXIST, @data if @data && (File.exist?(@data) || File.symlink?(@data))
        end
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
        if @restore
          # R announces the restored transport. Wait for a real round trip
          # through kw_resume before the caller commits a replacement disk.
          raise IOError, "guest failed to resume" unless exec("/bin/true").success?
        end
        # A ready transport can also belong to the unkernel rescue shell.
        # Validate both fresh and resumed sessions before returning control.
        raise IOError, "guest root check failed" if @root_check && @root_check.call(self) != true
        @relay&.start(self)
        return self if @restore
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

      # Snapshot a live session. An ID keeps late packets from a timed-out
      # request out of any subsequent capture.
      def snapshot(path, metadata: {}, timeout: @timeout, resume_network: true)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        return capture(path, metadata, deadline) unless @relay
        @relay.snapshot(self, resume_network) { capture(path, metadata, deadline) }
      end

      def capture(path, metadata, deadline)
        # An EXIT can wake exec just before its final RESET passes through
        # the device pipe. Discard that cut and ask again behind the queued
        # packets. Never publish a mismatched stream or extend the deadline.
        attempts = 0
        begin
          attempts += 1
          capture_once(path, metadata, deadline)
        rescue Vsock::InFlight
          retry if attempts < 3 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          raise
        end
      end

      def capture_once(path, metadata, deadline)
        Snapshot.create(path, snapshot_devices, metadata) do |memory, disk, services|
          done = Queue.new
          begin
            @snapshot_lock.synchronize do
              raise IOError, "guest has exited" unless alive? && !@ready.closed?
              raise IOError, "snapshot already pending" if @capture
              id = [@sequence += 1].pack("V")
              @capture = {id: id, memory: memory, disk: disk, services: services, done: done}
              deliver("Q", id)
            end
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            result = done.pop(timeout: [remaining, 0].max)
            raise result if result.is_a?(Exception)
            raise Timeout::Error, "snapshot timed out" unless result
          ensure
            @snapshot_lock.synchronize { @capture = nil if @capture && @capture[:done] == done }
          end
        end
      end

      def snapshot_devices
        raise ArgumentError, "snapshots require a command session without display" if !@commands || @show_display
        devices = {"guest" => @guest, "data" => !!@data, "net" => @net.to_s}
        devices["network_relay"] = 1 if @relay
        devices["share"] = [File.expand_path(@share), @share_target] if @share
        devices
      end
      private :snapshot_devices, :capture_once, :capture

      # The last finished worker, independent of the VM's memory stats.
      def wasi_last_profile
        @wasi_server&.last_profile
      end

      def wasi_cache_stats
        @wasi_server&.cache&.stats
      end

      # Sample the VM thread over the device pipes, independently of kwtty.
      # Discard late replies rather than returning them to a later caller.
      def memory_stats(timeout: 5)
        done = Queue.new
        id = nil
        @memory_lock.synchronize do
          raise IOError, "guest has exited" unless alive? && !@ready.closed?
          raise IOError, "host does not support memory statistics" unless @memory_supported
          id = [@memory_sequence += 1].pack("V")
          @memory_requests[id] = done
          deliver("G", id)
        end
        bytes = done.pop(timeout: timeout)
        raise EOFError, "guest exited during memory query" if !bytes && done.closed?
        raise Timeout::Error, "memory query timed out" unless bytes
        MemoryStats.decode(bytes).merge(kwwasi: @wasi_server&.memory_stats)
      ensure
        @memory_lock.synchronize { @memory_requests.delete(id) } if id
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
        # The device belongs to the snapshot. Its host backend is chosen
        # afresh on each boot, before the VM can send its first frame.
        features << "net" if @net
        if @network_args
          require_relative "helper"
          args = @network_args.dup
          Kwnet.append_guest_forwards(args, @relay.bind_proxies) if @relay
          @network = Helper.new("kwnet", "slirp >= 4.9", *args, executable: @kwnet_path) do |frame|
            deliver("N", frame) if @replies && @replies.size < 256
          end
        end
        features << "display" if @show_display
        features << "disk" if @data
        features << "vsock" if @commands || @wasi_command
        features << "restore" if @restore
        env = { "WARDITE_UNKERNEL_DEVICES" => features.join(","),
                "WARDITE_UNKERNEL_IDLE_GC" => @idle_gc ? "1" : nil,
                "WARDITE_UNKERNEL_EXEC" => @commands ? "1" : nil }
        commands = @restore ? @restore.services.fetch("commands", []) : []
        env["WARDITE_UNKERNEL_TTY_PORTS"] = commands.map { |state| state.fetch("local") }.join(",")
        if @restore && @root
          env["WARDITE_UNKERNEL_SHARE_PORT"] = @restore.services.fetch("9p").fetch("remote").to_s
        else
          env["WARDITE_UNKERNEL_SHARE_PORT"] = nil
        end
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
        pid = if @restore
          @restore.memory do |memory|
            Process.spawn(env, *@command, 3 => recv_io, 4 => send_io, 5 => memory, **io)
          end
        else
          Process.spawn(env, *@command, 3 => recv_io, 4 => send_io, **io)
        end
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
        @memory_lock.synchronize { @memory_requests.each_value(&:close) }
        @snapshot_lock.synchronize { @capture[:done] << EOFError.new("guest exited during snapshot") if @capture }
        @network&.close
        @display&.close
        @vsock&.close
        @relay&.close
        @wasi_server&.join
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

      def capture_frame(tag, body)
        @snapshot_lock.synchronize do
          request = @capture
          return unless request && body.byteslice(0, 4) == request[:id]
          bytes = body.byteslice(4..)
          if tag == "C"
            request[:memory].write(bytes)
            return
          end
          raise IOError, bytes if tag == "T"
          request[:services]["commands"] = @vsock.snapshot_commands(bytes.unpack1("V"))
          request[:services]["network_relay"] = @relay.addresses if @relay
          request[:services]["9p"] = @vsock.snapshot_service(NineP::PORT) if @root
          # No subsequent guest write can reach Disk until this returns.
          if @disk
            File.open(request[:disk], "wbx", 0o600) do |io|
              @disk.snapshot(io)
              io.fsync
            end
          end
          request[:done] << true
          @capture = nil
        rescue StandardError => error
          # Storage errors must not bring down the running guest.
          request[:done] << error
          @capture = nil
        end
      end
      private :capture_frame

      def handle(tag, body)
        case tag
        when "I"
          if @data
            @disk = if @restore
              @restore.disk { |disk| Disk.new(@data, body, snapshot: disk) }
            else
              Disk.new(@data, body)
            end
          end
          if @show_display
            require_relative "display"
            @display = Display.new(pointer: @pointer) { |type, bytes| deliver(type, bytes) }
          end
          @out.write([@disk ? @disk.size : 0].pack("Q<"))
        when "C", "T", "W" then capture_frame(tag, body)
        when "G"
          @memory_lock.synchronize do
            @memory_requests.delete(body.byteslice(0, 4))&.push(body.byteslice(4..))
          end
        when "A" then @display.attach(body)
        when "M" then @display.mask = body.unpack1("V")
        when "F" then @display.show(body)
        when "D" then @display.show(body, delta: true)
        when "N"
          return unless @network
          Kwnet.transmit(body) { |frame| @network.write(frame) }
        when "S"
          @vsock = Vsock.new(*body.unpack("V2")) { |packet| deliver("V", packet) }
          if @wasi_command
            @wasi_server = WasiServer.new(@vsock, @wasi_command, cache: @wasi_cache, profile: @wasi_profile)
          end
          @relay&.attach(@vsock)
          @vsock.restore_commands(@restore.services.fetch("commands", [])) if @restore
          if @root
            @vsock.listen(NineP::PORT) { NineP.new(@root) }
            @vsock.restore_service(NineP::PORT, @restore.services.fetch("9p")) if @restore
          end
        when "R"
          raise IOError, "kwvsock unavailable" unless @vsock
          @memory_supported = body == MemoryStats::CAPABILITY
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
