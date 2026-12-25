# frozen_string_literal: true
# rbs_inline: enabled

module Wardite
  module Unkernel
    # Fixed-width counters on the private device pipes. An old controller
    # ignores the ready payload. A new controller never probes an old host
    # with an unknown device tag, which would terminate the guest.
    class MemoryStats
      CAPABILITY = "memory-v1"
      RUNTIME = %i[
        linear_memory_bytes prepared_functions pending_functions
        mir_bytecode_bytes mir_instruction_bytes mir_metadata_bytes
        mir_cache_entry_bytes mir_cache_buffer_bytes wmir_mapped_bytes
        wmir_record_bytes jit_code_bytes
      ].freeze
      LINKED = %i[
        linked_instances prepared_functions pending_functions
        mir_bytecode_bytes mir_instruction_bytes mir_metadata_bytes jit_code_bytes
      ].freeze
      KWEMU = %i[enabled compiled failed freed active_slots].freeze
      HOST = %i[initrd_bytes root_image_bytes].freeze

      # @rbs vm: Wardite::Efflorescence::VM
      # @rbs kwemu: Kwemu
      # @rbs initrd_bytes: Integer
      # @rbs root_image_bytes: Integer
      def initialize(vm, kwemu, initrd_bytes, root_image_bytes)
        @vm = vm
        @kwemu = kwemu
        @initrd_bytes = initrd_bytes
        @root_image_bytes = root_image_bytes
      end

      # @rbs stats: Hash[Symbol, Integer]
      def self.encode_runtime(stats)
        RUNTIME.map { |key| stats.fetch(key) }.pack("Q<*")
      end

      # Only the VM thread may walk the live function tables. The linked
      # instances import the kernel's memory, so take just their code sizes.
      def encode
        kernel = MemoryStats.encode_runtime(@vm.memory_stats)
        linked = @vm.linked_memory_stats
        code = LINKED.map { |key| linked.fetch(key) }
        counts = [@kwemu.caps.zero? ? 0 : 1, @kwemu.compiled, @kwemu.failed, @kwemu.freed, @kwemu.active_slots]
        kernel + (code + counts + [@initrd_bytes, @root_image_bytes]).pack("Q<*")
      end

      def self.decode(bytes)
        size = RUNTIME.size + LINKED.size + KWEMU.size + HOST.size
        raise IOError, "invalid memory statistics" unless bytes.bytesize == size * 8
        values = bytes.unpack("Q<*")
        kernel = RUNTIME.zip(values.shift(RUNTIME.size)).to_h
        kwemu = (LINKED + KWEMU).zip(values.shift(LINKED.size + KWEMU.size)).to_h
        kwemu[:enabled] = kwemu[:enabled] == 1
        {kernel: kernel, kwemu: kwemu, host: HOST.zip(values).to_h}
      end
    end
  end
end
