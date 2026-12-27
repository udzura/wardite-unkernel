# frozen_string_literal: true

require_relative "wasi_worker_memory"

module Wardite
  module Unkernel
    # Owned by one vsock connection. Use the controller's clock throughout,
    # including for worker checkpoints. No guest paths, arguments or data.
    class WasiProfile
      OPERATIONS = %i[
        read pread write pwrite seek close fstat fdstat setfl openat statat readdir
        mkdirat unlinkat renameat readlinkat symlinkat ftruncate fsync utimens linkat
        poll renumber accept recv send shutdown spawn allocate
      ].freeze
      CHECKPOINTS = {"PB" => :startup, "PD" => :decode, "PR" => :instantiate, "PX" => :execute}.freeze

      BOUNDARIES = %i[before_load after_decode before_execute after_execute].freeze

      def self.now
        Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
      end

      def initialize
        @connected = @last = WasiProfile.now
        @phases = {}
        @requests = {}
        @memory = {}
        @mir_hit = false
        @next = 0
      end

      def mark(name, time = WasiProfile.now)
        @phases[name] = @phases.fetch(name, 0) + (time - @last)
        @last = time
      end

      def module_ready(received, size, hit)
        mark(:start, received)
        mark(:module)
        @wasm_bytes = size
        @transfer_hit = hit
      end

      def checkpoint(tag, pid)
        phase = CHECKPOINTS[tag]
        unless phase && phase == CHECKPOINTS.values[@next]
          raise KwWasi::ProtocolError, "unexpected worker checkpoint"
        end
        mark(phase)
        @memory[BOUNDARIES.fetch(@next)] = WasiWorkerMemory.sample(pid)&.freeze
        mark(:sampling)
        @next += 1
      end

      def mir_hit!
        @mir_hit = true
      end

      def exchange(link, op, payload)
        before = WasiProfile.now
        reply = link.exchange(op, payload)
        duration = WasiProfile.now - before
        key = OPERATIONS.fetch(op - 16)
        row = @requests[key] ||= {count: 0, request_bytes: 0, reply_bytes: 0, wait_ns: 0, errors: 0}
        row[:count] += 1
        row[:request_bytes] += payload.bytesize
        row[:reply_bytes] += reply.bytesize
        row[:wait_ns] += duration
        row[:errors] += 1 unless reply.unpack1("V").zero?
        reply
      end

      def worker_exit
        @exited = true
        mark(@next == CHECKPOINTS.size ? :exit : :unattributed)
      end

      def finish(status)
        mark(@exited ? :cleanup : :unattributed)
        @requests.each_value(&:freeze)
        {connected_ns: @connected, finished_ns: @last, status: status,
         complete: @phases.key?(:exit), wasm_bytes: @wasm_bytes,
         transfer_hit: @transfer_hit, mir_hit: @mir_hit,
         phases_ns: @phases.freeze, requests: @requests.freeze, memory: @memory.freeze}.freeze
      end
    end
  end
end
