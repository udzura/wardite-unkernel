# frozen_string_literal: true
# rbs_inline: enabled

require "wardite"
require_relative "version"
require_relative "devices"
require_relative "machine_state"
require_relative "idle_gc"
require_relative "kwemu"
require "wardite/efflorescence/wasi" unless RUBY_ENGINE == "spinel"

module Wardite
  module Unkernel
    # One CPU and one guest per Host. Boot returns the guest exit status.
    class Host
      attr_reader :pending

      # @rbs @devices: DeviceLink?
      def initialize(alpine_path: "", console: true, input: "", devices: "", commands: false,
                     kwemu_jit: false, verbose: false, idle_gc: false)
        @features = devices.split(",")
        raise ArgumentError, "commands require the vsock device" if commands && !@features.include?("vsock")
        @state = MachineState.new
        @idle_gc = idle_gc ? IdleGC.new(@state, verbose) : nil
        @restoring = @features.include?("restore")
        @verbose = verbose
        @started = false
        @finished = false
        @status = 0
        alpine = !alpine_path.empty?
        @kwemu = Kwemu.new(kwemu_jit)
        @devices = nil
        @data_index = alpine ? 1 : 0
        @initrd = "".b
        @offset = 0
        @disk = alpine ? File.binread(alpine_path) : "".b
        @commands = commands
        @interactive = console
        @initial_input = input.b
        @stdin_closed = false
        @prev = @target = @fresh = @dead = 0
        @switches = @forks = @reads = @polls = @yields = 0
        @pending = @output = "".b
        @ready = false
      end

      # @rbs wasm_path: String
      # @rbs return: Integer
      def boot(wasm_path)
        raise "host already started" if @started
        @started = true
        ins = File.open(wasm_path, "rb") do |file|
          Wardite::BinaryLoader.load_from_buffer(file,
            custom_sections: ["unkernel.initrd", "unkernel.cmdline", "unkernel.datadisk"],
            host: -> (info) { imports(info) })
        end
        if @verbose
          runtime = RUBY_ENGINE
          unless RUBY_ENGINE == "spinel"
            runtime = defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled? ? "yjit" : "cruby"
          end
          abi = ins.runtime.call_unboxed("kw_abi_version", [])
          $stderr.puts "[host] #{runtime} Wardite #{Wardite::VERSION}, kw_abi_version=#{abi}"
        end
        attach(ins)
        run(ins.runtime)
      ensure
        @devices&.memory_stats = nil
      end

      # The VM's host call stays on this task's Fiber. When another task switches
      # back here, @prev identifies that other task, as required by __switch_to.
      def switch_to(args)
        @prev, @target = args.fetch(0).value.to_i, args.fetch(1).value.to_i
        @fresh, @dead = args.fetch(2).value.to_i, args.fetch(3).value.to_i
        @switches += 1
        Fiber.yield(0)
        @prev
      end

      # @rbs vm: Wardite::Efflorescence::VM
      def run(vm)
        schedule(vm, vm.task(@restoring ? "kw_resume" : "_start", []))
      end

      # A suspended task belongs to the host thread that started it.
      def drop_stack(task)
        saved = @parked.delete(task)
        saved.discard if saved
        nil
      end

      def schedule(vm, current)
        @parked = {} #: Hash[Integer, Wardite::Efflorescence::Task]
        loop do
          current.resume
          break if @finished
          raise "task returned" unless current.alive?
          if @dead == 0
            @parked[@prev] = current
          else
            current.discard
          end
          if @fresh != 0
            drop_stack(@target)
            @forks += 1
            current = vm.task("ret_from_fork", [@prev, @target])
          else
            current = @parked.delete(@target) || raise("missing task #{@target}")
          end
        end
        @status
      ensure
        current.discard if current
        @parked.each_value { |task| task.discard }
        @parked.clear
      end

      # The bundled initramfs is the only accessible file. fd 3 is /, fd 4 is initrd.
      def preopen(m, a)
        return 8 unless a[0].value == 3
        m.write_bytes(a[1].value, [0, 1].pack("V2"))
        0
      end

      def open_initrd(m, a)
        return 44 unless a[0].value == 3 && m.read_bytes(a[2].value, a[3].value) == "initrd"
        @offset = 0
        m.write_bytes(a[8].value, [4].pack("V"))
        0
      end

      def file_stat(m, a)
        return 8 unless a[0].value == 4
        m.write_bytes(a[1].value, [4, 1, @initrd.bytesize].pack("x16Cx7Q<Q<x24"))
        0
      end

      # The kernel always passes a single iovec for these calls.
      def input(m, a)
        fd, iov, n, dst = a.map { |arg| arg.value.to_i }
        raise "unexpected readv" unless n == 1
        size = m.read_u32(iov + 4)
        if fd == 4
          bytes = @initrd.byteslice(@offset, size).to_s
          @offset += bytes.bytesize
        elsif fd == 0
          return 6 if @pending.empty?
          bytes = @pending.byteslice(0, size).to_s
          @pending = @pending.byteslice(bytes.bytesize, @pending.bytesize).to_s
        else
          return 8
        end
        m.write_bytes(m.read_u32(iov), bytes)
        m.write_bytes(dst, [bytes.bytesize].pack("V"))
        0
      end

      # @rbs wasi: Wardite::WasiSnapshotPreview1
      def output(store, args, wasi)
        result = wasi.fd_write(store, args)
        STDOUT.flush
        unless @ready
          m = store.memories.fetch(0)
          pos = args.fetch(1).value.to_i
          @output += m.read_bytes(m.read_u32(pos), m.read_u32(pos + 4))
          if @output.include?("\e[6n")
            @ready = true
            # kwvsock registers much earlier. Running commands alongside the
            # login shell can exhaust kwtty's 50 ms post-exit drain interval.
            link = @devices
            link.send_frame("R", MemoryStats::CAPABILITY) if link && @commands
            @pending = @initial_input
          end
        end
        result
      end

      # Only the kernel's two subscription types: fd 0 and a relative monotonic clock.
      # The kernel raises the console IRQ itself when a poll reports stdin ready.
      def poll(m, args)
        inp, out, n, dst = args.map { |a| a.value.to_i }
        @polls += 1
        delay = -1
        clock = stdin = -1
        n.times do |i|
          b = inp + 48 * i
          if m.read_u8(b + 8) == 0
            delay = m.read_u32(b + 24) + m.read_u32(b + 28) * 4294967296
            clock = b
          elsif m.read_u8(b + 8) == 1
            stdin = b
          end
        end
        timeout = delay < 0 ? 0.1 : delay / 1e9
        idle = @idle_gc
        link = @devices
        woke = false
        if @pending.empty?
          console = @interactive && @ready && !@stdin_closed && stdin >= 0
          readers = []
          readers << STDIN if console
          readers << link.reader if link
          if link && m.read_u32(link.irq) != 0
            woke = true
          elsif link && link.frame_pending
            woke = link.pump(m)
          else
            if idle && @ready && timeout > 0
              if link && link.busy?
                idle.activity
              else
                timeout = idle.before_wait(timeout, readers)
              end
            end
            if wait_for_events(readers, timeout)
              woke = true
              link.pump(m) if link
              if console && IO.select([STDIN], nil, nil, 0.0)
                begin
                  @pending = STDIN.readpartial(512)
                rescue EOFError
                  @stdin_closed = true
                end
              end
            end
          end
        end
        idle.activity if idle && (woke || !@pending.empty?)
        if stdin >= 0 && !@pending.empty?
          m.write_bytes(out, m.read_bytes(stdin, 8) + [0, 1, @pending.bytesize, 0].pack("vCx5Q<Q<"))
        elsif clock >= 0 && !woke
          m.write_bytes(out, m.read_bytes(clock, 8) + ("\0" * 24))
        else
          m.write_bytes(dst, [0].pack("V"))
          return 0
        end
        m.write_bytes(dst, [1].pack("V"))
        0
      end

      def wait_for_events(readers, timeout)
        if readers.empty?
          sleep(timeout) if timeout > 0
          return false
        end
        !!IO.select(readers, nil, nil, timeout)
      end

      # @rbs ins: Wardite::Instance
      def attach(ins)
        link = @devices
        return unless link
        word = ins.exports["wasm_host_irqs"]
        raise "no host IRQ word" unless word.is_a?(Wardite::Global)
        link.irq = word.value.value.to_i
        return unless @commands
        link.memory_stats = MemoryStats.new(ins.runtime, @kwemu, @initrd.bytesize, @disk.bytesize)
        banner = ins.exports["linux_banner"]
        m = ins.store.memories.fetch(0)
        if banner.is_a?(Wardite::Global)
          name = m.read_bytes(banner.value.value.to_i, 512).split("\0").first.to_s
          @state.configure(name, @disk.bytesize, link.size, @features.include?("net"))
        end
        return unless @restoring
        input = IO.new(5, "rb")
        @state.restore(input, m, link.irq)
        input.close
        @pending = @state.pending
        @ready = true
        link.send_frame("S", @state.vsock)
        link.send_frame("R", MemoryStats::CAPABILITY)
      end

      def yield_once
        @yields += 1
        0
      end

      # The optional kwdata disk follows the read-only distro image.
      def block_info(m, a)
        link = @devices
        if link && link.size > 0 && a[0].value == @data_index
          m.write_bytes(a[1].value, [link.size, 2, 512].pack("Q<VV"))
          return 0
        end
        return -19 if @disk.empty? || a[0].value != 0
        m.write_bytes(a[1].value, [@disk.bytesize, 1, 512].pack("Q<VV"))
        0
      end

      def block_submit(m, p)
        return -5 unless m.range?(p, 32)
        link = @devices
        return link.submit(m, p) if link && link.size > 0 && m.read_u32(p) == @data_index
        return -19 if @disk.empty? || m.read_u32(p) != 0
        op = m.read_u32(p + 4)
        return 0 if op == 2
        return -30 if op != 0
        return -5 if m.read_u32(p + 12) != 0 || m.read_u32(p + 20) != 0
        pos = m.read_u32(p + 8) * 512
        stop = pos + m.read_u32(p + 16)
        n = m.read_u32(p + 24)
        return -5 if stop > @disk.bytesize || n > 128
        n.times do |i|
          q = p + 32 + 16 * i
          len = m.read_u32(q + 8)
          return -5 if m.read_u32(q + 4) != 0 || m.read_u32(q + 12) != 0 || pos + len > stop
          m.write_bytes(m.read_u32(q), @disk.byteslice(pos, len).to_s)
          pos += len
        end
        return -5 if pos != stop
        @reads += 1
        0
      end

      def kernel_memory
        Wardite::Memory.new(MachineState::PAGES, MachineState::PAGES)
      end

      # @rbs info: Wardite::ModuleInfo
      def imports(info)
        @initrd = info.custom_sections.fetch("unkernel.initrd").fetch(0)
        cmd = info.custom_sections.fetch("unkernel.cmdline").fetch(0)
        features = @features
        unless features.empty?
          @devices = DeviceLink.new(info.custom_sections.fetch("unkernel.datadisk").fetch(0))
        end
        host = self
        env = Wardite::HashModule.new({})
        env.memories[:memory] = kernel_memory
        uk = Wardite::HashModule.new({})
        info.function_imports.each do |mod, name, params, results|
          next unless mod == "unkernel"
          uk.register_function(name.to_sym, -> (_s, _a) { raise "unsupported import #{name}" })
        end
        link = @devices
        display = features.include?("display")
        state = @state
        uk.register_function(:wasm_snapshot_point, -> (s, a) {
          link ? state.capture(s.memories.fetch(0), link, a, host.pending) : -19
        })
        uk.register_function(:wasm_switch_to, -> (s, a) {
          link.scheduling_point(s.memories.fetch(0)) if link && display
          host.switch_to(a)
        })
        %w[fb serial shm usb input camera bt sound vsock].each do |key|
          uk.register_function("wasm_driver_#{key}_init".to_sym, -> (_s, _a) { -19 })
        end
        uk.register_function(:wasm_driver_net_init, -> (_s, _a) { -1 })
        uk.register_function(:wasm_driver_virtio_init, -> (_s, _a) { 0 })
        uk.register_function(:wasm_driver_console_size, -> (_s, _a) { 0 })
        jit = @kwemu
        uk.register_function(:kw_host_jit_caps, -> (_s, _a) { jit.caps })
        uk.register_function(:kw_host_jit_compile, -> (s, a) {
          jit.compile(s, a[0].value.to_i, a[1].value.to_i, a[2].value.to_i)
        })
        uk.register_function(:kw_host_jit_free, -> (_s, a) { jit.free(a[0].value.to_i) })
        uk.register_function(:wasm_driver_block_info, -> (s, a) { host.block_info(s.memories.fetch(0), a) })
        uk.register_function(:wasm_driver_block_submit, -> (s, a) { host.block_submit(s.memories.fetch(0), a[0].value.to_i) })
        uk.register_function(:wasm_driver_block_reap, -> (_s, _a) { link ? link.reap : 0 })

        if link && display
          uk.register_function(:wasm_driver_fb_init, -> (_s, _a) { 0 })
          uk.register_function(:wasm_driver_fb_mode, -> (_s, _a) { (640 << 16) | 480 })
          uk.register_function(:wasm_driver_fb_attach, -> (s, a) {
            link.framebuffer(s.memories.fetch(0), a[0].value.to_i, a[1].value.to_i,
              a[2].value.to_i, a[3].value.to_i, a[4].value.to_i)
          })
          uk.register_function(:wasm_driver_input_init, -> (_s, _a) { 0 })
          uk.register_function(:wasm_driver_input_state, -> (_s, a) {
            link.send_frame("M", [a[0].value.to_i].pack("V"))
            nil
          })
          uk.register_function(:wasm_driver_input_read, -> (s, a) {
            link.input_read(s.memories.fetch(0), a[0].value.to_i, a[1].value.to_i)
          })
        end

        if link && features.include?("net")
          uk.register_function(:wasm_driver_net_init, -> (s, a) {
            s.memories.fetch(0).write_bytes(a[0].value.to_i, [2, 0, 0, 0, 0, 15].pack("C6"))
            0
          })
          uk.register_function(:wasm_driver_net_send, -> (s, a) {
            length = a[1].value.to_i
            link.send_frame("N", s.memories.fetch(0).read_bytes(a[0].value.to_i, length)) if length <= 65549
            length
          })
          uk.register_function(:wasm_driver_net_rx_len, -> (_s, _a) { link.net_length })
          uk.register_function(:wasm_driver_net_recv, -> (s, a) {
            link.net_receive(s.memories.fetch(0), a[0].value.to_i, a[1].value.to_i)
          })
        end

        if link && features.include?("vsock")
          uk.register_function(:wasm_driver_vsock_init, -> (_s, a) {
            state.vsock = [a[0].value.to_i, a[1].value.to_i].pack("V2")
            link.send_frame("S", state.vsock)
            0
          })
          uk.register_function(:wasm_driver_vsock_send, -> (s, a) {
            m = s.memories.fetch(0)
            link.send_frame("V", m.read_bytes(a[0].value.to_i, 44) + m.read_bytes(a[1].value.to_i, a[2].value.to_i))
            0
          })
          uk.register_function(:wasm_driver_vsock_rx_len, -> (_s, _a) { link.vsock_length })
          uk.register_function(:wasm_driver_vsock_recv, -> (s, a) {
            link.vsock_receive(s.memories.fetch(0), a[0].value.to_i, a[1].value.to_i)
          })
          # Keep only exact port pairs reconstructed by the controller.
          tty_ports = @restoring ? ENV["WARDITE_UNKERNEL_TTY_PORTS"].to_s.split(",") : []
          share_port = @restoring ? ENV["WARDITE_UNKERNEL_SHARE_PORT"].to_s.to_i : 0
          uk.register_function(:wasm_driver_vsock_keep, -> (_s, a) {
            guest_port = a[0].value.to_i
            host_port = a[1].value.to_i
            if guest_port == 1022 && tty_ports.include?(host_port.to_s)
              1
            else
              share_port > 0 && guest_port == share_port && host_port == 564 ? 1 : 0
            end
          })
        end

        wasi = Wardite::WasiSnapshotPreview1.new(argv: ["vmlinux", cmd])
        wasi.override(:fd_prestat_get, -> (s, a) { host.preopen(s.memories.fetch(0), a) })
        wasi.override(:path_open, -> (s, a) { host.open_initrd(s.memories.fetch(0), a) })
        wasi.override(:fd_filestat_get, -> (s, a) { host.file_stat(s.memories.fetch(0), a) })
        wasi.override(:fd_close, -> (_s, a) { a[0].value == 4 ? 0 : 8 })
        if link
          # Every kernel slice reads the clock before checking wasm_host_irqs.
          idle = @idle_gc
          wasi.override(:clock_time_get, -> (s, a) {
            m = s.memories.fetch(0)
            idle.activity if link.pump(m) && idle
            if a[0].value.to_i == 1
              m.write_bytes(a[2].value.to_i, [state.monotonic].pack("Q<"))
              0
            else
              wasi.clock_time_get(s, a)
            end
          })
        end
        wasi.override(:sched_yield, -> (s, _a) {
          link.scheduling_point(s.memories.fetch(0)) if link && display
          host.yield_once
        })
        wasi.override(:poll_oneoff, -> (s, a) { host.poll(s.memories.fetch(0), a) })
        wasi.override(:fd_read, -> (s, a) { host.input(s.memories.fetch(0), a) })
        wasi.override(:fd_write, -> (s, a) { host.output(s, a, wasi) })
        wasi.override(:proc_exit, -> (_s, a) { host.finish(a.fetch(0).value.to_i) })

        {env: env, unkernel: uk, wasi_snapshot_preview1: wasi}
      end

      def finish(code)
        if @verbose && @kwemu.caps != 0
          $stderr.puts "[kwemu] compiled=#{@kwemu.compiled} failed=#{@kwemu.failed} freed=#{@kwemu.freed}"
        end
        $stderr.puts "[host] exit=#{code} switches=#{@switches} forks=#{@forks} polls=#{@polls} yields=#{@yields} block_reads=#{@reads}" if @verbose
        # Return to the scheduler even when proc_exit came from a parked task.
        @status = code
        @finished = true
        Fiber.yield(0)
        nil
      end
    end
  end
end
