# frozen_string_literal: true

require_relative "host"
require_relative "interrupts"

module Wardite
  module Unkernel
    # One Wardite instance, stack scheduler and host thread per CPU. Only
    # linear memory is shared. The kernel routes device requests to CPU 0.
    class SmpHost < Host
      CPUS = 2

      def boot(path)
        raise "SMP restore is unavailable" if @restoring
        raise "SMP kwemu JIT is unavailable" unless @kwemu.caps == 0
        @path = path
        @interrupts = Interrupts.new
        @console_lock = Mutex.new
        super(path)
      ensure
        # Linux parks the stopped secondary in an indefinite memory.atomic.wait.
        if (worker = @worker)
          worker.kill
          worker.join
        end
        @interrupts.close if @interrupts
      end

      # The login shell may run on either CPU. Keep the prompt detector and
      # the transition to the command transport on the same host as the TTY.
      def output(store, args, wasi)
        @console_lock.synchronize { super(store, args, wasi) }
      end

      def kernel_memory
        @memory = SmpMemory.new(MachineState::PAGES, @interrupts)
      end

      def wait_for_events(readers, timeout)
        woke = @interrupts.wait_for_events(readers, timeout)
        status = @interrupts.exit_status
        finish(status) if status
        woke
      end

      def imports(info)
        # Bring both CPUs online before the shell can service a first command.
        args = info.custom_sections.fetch("unkernel.cmdline")
        args[0] = args.fetch(0) + " kw.smp=boot"
        bindings = super(info)
        uk = bindings.fetch(:unkernel)
        register_cpu(uk)
        uk.register_function(:wasm_snapshot_point, -> (_s, _a) { -19 })
        bindings
      end

      def attach(instance)
        flag = instance.exports["__wasm_init_memory_flag"]
        raise "expected an SMP kernel" unless flag.is_a?(Wardite::Global)
        @flag = flag.value.value.to_i
        word = instance.exports["wasm_host_irqs"]
        raise "no host IRQ word" unless word.is_a?(Wardite::Global)
        @interrupts.irq = word.value.value.to_i
        @devices.irq_access = Efflorescence::StoreAccess.new(instance.store) if @devices
        super(instance)
      end

      def register_cpu(uk)
        cpu = self
        uk.register_function(:wasm_init_flag, -> (_s, _a) { cpu.init_flag })
        uk.register_function(:wasm_cpu_count, -> (_s, _a) { CPUS })
        uk.register_function(:wasm_cpu_start, -> (_s, a) { cpu.start_cpu(a[0].value.to_i, a[1].value.to_i) })
        uk.register_function(:wasm_stack_drop, -> (_s, a) { cpu.drop_stack(a[0].value.to_i) })
        uk.register_function(:wasm_dump_stacktrace, -> (s, a) {
          s.memories.fetch(0).write_bytes(a[0].value.to_i, "\0") if a[1].value.to_i > 0
          nil
        })
      end

      def init_flag
        @flag
      end

      def start_cpu(number, idle)
        return -38 if number != 1 || @worker || @idle
        memory, flag, path, primary = @memory, @flag, @path, self
        # The module start function must skip the active data segments here.
        raise "SMP memory was not initialized" unless flag && flag > 0 && memory.read_u32(flag) == 2
        owner, interrupts = Thread.current, @interrupts
        @worker = Thread.new do
          begin
            status = SmpHost.new.secondary(path, memory, flag, idle, primary)
            interrupts.finish(status)
          rescue StandardError => error
            owner.raise(RuntimeError, "CPU 1 failed: #{error.message}")
          end
        end
        0
      end

      def secondary(path, memory, flag, idle, primary)
        @idle, @flag = idle, flag
        env = Wardite::HashModule.new({})
        env.memories[:memory] = memory
        uk = Wardite::HashModule.new({})
        cpu = self
        instance = File.open(path, "rb") do |file|
          Wardite::BinaryLoader.load_from_buffer(file, host: -> (info) {
            info.function_imports.each do |mod, name, _params, _results|
              next unless mod == "unkernel"
              uk.register_function(name.to_sym, -> (_s, _a) { raise "CPU 0 only: #{name}" })
            end
            cpu.register_cpu(uk)
            uk.register_function(:wasm_switch_to, -> (_s, a) { cpu.switch_to(a) })
            uk.register_function(:kw_host_jit_caps, -> (_s, _a) { 0 })
            uk.register_function(:wasm_driver_block_submit, -> (_s, _a) { 2 }) # KWBLK_SUBMIT_DEFER
            wasi = Wardite::WasiSnapshotPreview1.new
            wasi.override(:fd_write, -> (s, a) { primary.output(s, a, wasi) })
            wasi.override(:proc_exit, -> (_s, a) { cpu.finish(a.fetch(0).value.to_i) })
            {env: env, unkernel: uk, wasi_snapshot_preview1: wasi}
          })
        end
        vm = instance.runtime
        schedule(vm, vm.task("kw_secondary_entry", [idle]))
      end
    end
  end
end
