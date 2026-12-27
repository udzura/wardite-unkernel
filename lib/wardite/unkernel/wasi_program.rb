# frozen_string_literal: true

require_relative "wasi_limits"
require_relative "wasi_files"
require_relative "wasi_poll"
require_relative "memory_stats"

module Wardite
  module Unkernel
    # Single-use worker for a wasm32-wasi command. Never connect a guest FD
    # to a host file or use the worker's process environment as WASI envp.
    class WasiProgram
      MAX_IO = 1 << 20
      # Linux asm-generic errno to WASI Preview 1, EIO for unmapped values.
      ERRNO = {
        1 => 63, 2 => 44, 3 => 71, 4 => 27, 5 => 29, 6 => 60, 7 => 1, 8 => 45,
        9 => 8, 10 => 12, 11 => 6, 12 => 48, 13 => 2, 14 => 21, 16 => 10,
        17 => 20, 18 => 75, 19 => 43, 20 => 54, 21 => 31, 22 => 28, 23 => 41,
        24 => 33, 25 => 59, 26 => 74, 27 => 22, 28 => 51, 29 => 70, 30 => 69,
        31 => 34, 32 => 64, 33 => 18, 34 => 68, 35 => 16, 36 => 37, 37 => 46,
        38 => 52, 39 => 55, 40 => 32, 42 => 49, 43 => 24, 67 => 47, 71 => 65,
        72 => 36, 74 => 9, 75 => 61, 84 => 25, 88 => 57, 89 => 17, 90 => 35,
        91 => 67, 92 => 50, 93 => 66, 94 => 58, 95 => 58, 97 => 5, 98 => 3,
        99 => 4, 100 => 38, 101 => 40, 102 => 39, 103 => 13, 104 => 15,
        105 => 42, 106 => 30, 107 => 53, 110 => 73, 111 => 14, 112 => 23,
        113 => 23, 114 => 7, 115 => 26, 116 => 72, 122 => 19, 125 => 11,
        130 => 62, 131 => 56
      }.freeze

      # @rbs @stats_runtime: Wardite::Efflorescence::VM?
      def initialize
        @stats_runtime = nil
        @profile_execution = false
        @args = []
        @env = []
        @response = "".b
        @realtime = @monotonic = @received = 0
        @preopen = 3
      end

      def run
        running = false
        head = read_exactly(16)
        @received = head.byteslice(8, 8).to_s.unpack1("Q<")
        start = read_exactly(head.unpack1("V"))
        @realtime = start.byteslice(64, 8).to_s.unpack1("Q<")
        @monotonic = start.byteslice(72, 8).to_s.unpack1("Q<")
        cursor = 80
        argc = start.byteslice(4, 4).to_s.unpack1("V")
        envc = start.byteslice(8, 4).to_s.unpack1("V")
        (argc + envc).times do |index|
          len = start.byteslice(cursor, 4).to_s.unpack1("V")
          value = start.byteslice(cursor + 4, len).to_s + "\0"
          if index < argc
            @args << value
          else
            @env << value
          end
          cursor += 4 + len
        end
        bytes = read_exactly(head.byteslice(4, 4).to_s.unpack1("V"))
        wasi = Wardite::WasiSnapshotPreview1.new
        Wardite::WasiSnapshotPreview1::IMPORT_PARAMETERS.each_key do |name|
          bind(wasi, name)
        end
        directory = ENV["WARDITE_UNKERNEL_WASI_CACHE"]
        profiling = ENV["WARDITE_UNKERNEL_WASI_PROFILE"] == "phases-v1"
        if profiling
          checkpoint("PB")
          # BinaryLoader calls the host hook after parsing sections, before
          # instantiating the module. Leave the normal import path untouched.
          instance = Wardite::BinaryLoader.load_from_buffer(StringIO.new(bytes),
            enable_wasi: false, mir_cache: directory, mir_cache_verify: :sha256,
            host: -> (_info) do
              checkpoint("PD")
              {wasi_snapshot_preview1: wasi}
            end)
        else
          instance = Wardite::BinaryLoader.load_from_buffer(StringIO.new(bytes),
            enable_wasi: false, import_object: {wasi_snapshot_preview1: wasi},
            mir_cache: directory, mir_cache_verify: :sha256)
        end
        send_frame(0, "".b) if directory && instance.runtime.mir_cache_hit
        instance.store.memories.each do |m|
          m.max = [m.max || WasiLimits::PAGES, WasiLimits::PAGES].min
        end
        instance.store.tables.each do |table|
          table.max = [table.max || WasiLimits::TABLE, WasiLimits::TABLE].min
        end
        entry = instance.exports["_start"]
        unless entry.is_a?(Wardite::WasmFunction) && entry.callsig.empty? && entry.retsig.empty?
          raise "expected _start () -> ()"
        end
        if ENV["WARDITE_UNKERNEL_WASI_STATS"] == MemoryStats::CAPABILITY
          @stats_runtime = instance.runtime
          report_memory("L")
        end
        checkpoint("PR") if profiling
        @profile_execution = profiling
        running = true
        instance.runtime.call_unboxed("_start", [])
        finish(0, "")
      rescue StandardError => e
        finish(running ? 134 : 126, "kwwasi: " + e.message.to_s.byteslice(0, 512).to_s)
      end

      private

      # @rbs wasi: Wardite::WasiSnapshotPreview1
      # @rbs name: Symbol
      def bind(wasi, name)
        wasi.override(name, -> (store, args) {
          values = args.map do |arg|
            # fd_seek's only i64 is a signed delta. Interpret its bits before
            # Spinel narrows the unsigned Wardite value to a machine integer.
            if name == :fd_seek && arg.is_a?(Wardite::I64)
              arg.value_s.to_i
            else
              arg.value.to_i
            end
          end
          if name == :proc_exit
            finish(values.fetch(0), "")
            exit 0
          end
          dispatch(name, store.memories.fetch(0), values)
        })
      end

      def read_exactly(length)
        bytes = STDIN.read(length)
        raise "truncated worker input" unless bytes && bytes.bytesize == length
        bytes
      end

      def send_frame(op, payload)
        STDOUT.write([op, payload.bytesize].pack("V2") + payload)
        STDOUT.flush
      end

      # A worker may spend its entire lifetime between two controller
      # queries. Sample at the boundaries, never on individual WASI calls.
      def report_memory(phase)
        runtime = @stats_runtime
        return unless runtime
        bytes = begin
          MemoryStats.encode_runtime(runtime.memory_stats)
        rescue StandardError
          return
        end
        send_frame(0, phase + bytes)
      end

      # Synchronize only on the private worker pipes when explicitly requested.
      def checkpoint(tag)
        send_frame(0, tag)
        raise "bad profiling acknowledgement" unless read_exactly(1) == "!"
      end

      def finish(status, message)
        if @profile_execution
          @profile_execution = false
          checkpoint("PX")
        end
        report_memory("E")
        send_frame(3, [status].pack("V") + message.b)
      end

      def request(op, payload)
        send_frame(op, payload)
        reply = read_exactly(read_exactly(4).unpack1("V"))
        errno = reply.unpack1("V")
        @response = reply.byteslice(4..).to_s
        errno == 0 ? 0 : ERRNO.fetch(errno, 29)
      end

      def clock(id)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        (id == 0 ? @realtime : @monotonic) + (now - @received)
      end

      # @rbs m: Wardite::Memory
      # @rbs entries: Array[String]
      def strings(m, entries, sizes, first, second)
        total = entries.sum(&:bytesize)
        if sizes
          return 21 unless m.range?(first, 4) && m.range?(second, 4)
          m.write_bytes(first, [entries.size].pack("V"))
          m.write_bytes(second, [total].pack("V"))
        else
          return 21 unless m.range?(first, entries.size * 4) && m.range?(second, total)
          entries.each do |value|
            m.write_bytes(first, [second].pack("V"))
            m.write_bytes(second, value)
            first += 4
            second += value.bytesize
          end
        end
        0
      end

      # @rbs m: Wardite::Memory
      # @rbs a: Array[Integer]
      def transfer(m, a, write)
        fd, iov, count = a
        out = a.last
        positioned = a.size == 5
        return 28 if count > 1024
        return 21 unless m.range?(iov, count * 8) && m.range?(out, 4)
        data = "".b
        length = 0
        vectors = []
        count.times do |i|
          ptr = m.read_u32(iov + i * 8)
          size = m.read_u32(iov + i * 8 + 4)
          return 21 unless m.range?(ptr, size)
          size = [size, MAX_IO - length].min
          vectors << ptr << size
          data << m.read_bytes(ptr, size) if write
          length += size
        end
        if write
          header = positioned ? [fd, a[3]].pack("VQ<") : [fd].pack("V")
          err = request(positioned ? 19 : 18, header + data)
          return err unless err == 0
          return 29 unless @response.bytesize == 4 && @response.unpack1("V") <= length
          m.write_bytes(out, @response)
        else
          header = [fd, length].pack("V2")
          header << [a[3]].pack("Q<") if positioned
          err = request(positioned ? 17 : 16, header)
          return err unless err == 0
          return 29 if @response.bytesize > length
          offset = 0
          count.times do |i|
            n = [vectors.fetch(i * 2 + 1), @response.bytesize - offset].min
            m.write_bytes(vectors.fetch(i * 2), @response.byteslice(offset, n).to_s)
            offset += n
          end
          m.write_bytes(out, [offset].pack("V"))
        end
        0
      end

      # @rbs m: Wardite::Memory
      # @rbs a: Array[Integer]
      def dispatch(name, m, a)
        case name
        when :args_get, :args_sizes_get
          strings(m, @args, name == :args_sizes_get, a[0], a[1])
        when :environ_get, :environ_sizes_get
          strings(m, @env, name == :environ_sizes_get, a[0], a[1])
        when :clock_res_get, :clock_time_get
          return 28 if a[0] > 1
          return 21 unless m.range?(a.last, 8)
          m.write_bytes(a.last, [name == :clock_res_get ? 1 : clock(a[0])].pack("Q<"))
          0
        when :random_get
          return 21 unless m.range?(a[0], a[1])
          m.write_bytes(a[0], SecureRandom.random_bytes(a[1]))
          0
        when :poll_oneoff
          poll(m, a)
        when :sched_yield, :fd_advise
          0
        when :fd_read, :fd_write, :fd_pread, :fd_pwrite
          transfer(m, a, name == :fd_write || name == :fd_pwrite)
        when :fd_close
          err = request(21, [a[0]].pack("V"))
          @preopen = -1 if err == 0 && a[0] == @preopen
          err
        else
          files(name, m, a)
        end
      end
    end
  end
end
