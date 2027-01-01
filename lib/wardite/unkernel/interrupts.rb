# frozen_string_literal: true

require "wardite"

module Wardite
  module Unkernel
    # CPU 0 waits for device fds in poll_oneoff. An IPI on its Wasm IRQ
    # word must wake that same wait, even if it arrives just before select.
    class Interrupts < Efflorescence::SharedMemoryState
      attr_writer :irq
      attr_reader :exit_status

      def initialize
        super()
        @reader, @writer = IO.pipe
        @pending = false
      end

      # Wardite calls notify with the shared memory lock held. At most one
      # byte is outstanding, so writing the pipe never waits for CPU 0.
      def notify(address, count)
        woke = super(address, count)
        wake if address == @irq && count > 0
        woke
      end

      # Either CPU can execute poweroff. If CPU 1 does, the kernel stops
      # CPU 0 inside poll_oneoff until the host delivers the exit status.
      def finish(status)
        lock.synchronize do
          @exit_status = status
          wake
        end
      end

      def wake
        return if @pending
        @pending = true
        @writer.write("I")
        @writer.flush
      end
      private :wake

      def wait_for_events(readers, timeout)
        return false unless IO.select(readers + [@reader], nil, nil, timeout)
        lock.synchronize do
          if @pending
            @reader.readpartial(1)
            @pending = false
          end
        end
        true
      end

      def close
        @reader.close
        @writer.close
      end
    end

    class SmpMemory < Wardite::Memory
      def initialize(pages, interrupts)
        super(pages, pages, shared: true)
        @shared_state = interrupts
      end
    end
  end
end
