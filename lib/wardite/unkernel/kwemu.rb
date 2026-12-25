# frozen_string_literal: true
# rbs_inline: enabled

module Wardite
  module Unkernel
    # Host callbacks for src/emu/jitcore.zig. kwemu translates hot AArch64
    # blocks to Wasm. Wardite executes them in the kernel's memory and table.
    class Kwemu
      AVAILABLE = 1
      MEMORY32 = 2
      TABLE = 16

      attr_reader :compiled, :failed, :freed

      def initialize(enabled)
        @enabled = enabled
        @slots = {} #: Hash[Integer, Wardite::FunctionSlot]
        @compiled = @failed = @freed = 0
      end

      def caps
        @enabled ? AVAILABLE | MEMORY32 | TABLE : 0
      end

      def active_slots
        @slots.size
      end

      # @rbs store: Wardite::Store
      # @rbs offset: Integer
      # @rbs length: Integer
      # @rbs index: Integer
      # @rbs return: Integer
      def compile(store, offset, length, index)
        return -1 unless @enabled
        table = store.tables.fetch(0)
        slot = @slots[index] || table.function_slot(index)
        slot.replace_wasm(store.memories.fetch(0), offset, length, "f")
        @slots[index] = slot
        @compiled += 1
        # ABI v7 interprets 2 as doubling the hotness threshold for new blocks.
        2
      rescue StandardError => error
        warn "[kwemu] fallback: #{error.message}" if @failed == 0
        @failed += 1
        -1
      end

      def free(index)
        slot = @slots[index]
        if slot
          slot.restore
          @slots.delete(index)
          @freed += 1
        end
        nil
      end
    end
  end
end
