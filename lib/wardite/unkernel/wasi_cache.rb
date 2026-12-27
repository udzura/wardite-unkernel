# frozen_string_literal: true

require "digest"
require "fileutils"
require "tmpdir"

module Wardite
  module Unkernel
    # Private to a single VM. The interpreter supplies file identities, so
    # enable this optimization only for mutually trusted guest processes.
    class WasiCache
      attr_reader :directory

      def initialize(transfer: true, mir: true)
        @transfer = transfer
        @directory = Dir.mktmpdir("wardite-wasi-") if mir
        @lock = Mutex.new
        @modules = {}
        @identities = {}
        @bytes = @hits = @mir_hits = @uploads = 0
      end

      def stats
        @lock.synchronize do
          {uploads: @uploads, transfer_hits: @hits, mir_hits: @mir_hits, retained_bytes: @bytes}
        end
      end

      # Workers publish MIR2 by rename. Count only completed regular files
      # on demand, without reading their contents or changing eviction order.
      def memory_stats
        @lock.synchronize do
          files = bytes = 0
          names = @directory ? Dir.glob("*.mir2", base: @directory) : []
          names.each do |name|
            stat = File.lstat(File.join(@directory, name))
            next unless stat.file?
            files += 1
            bytes += stat.size
          rescue Errno::ENOENT
            # A published entry may disappear between enumeration and stat.
          end
          {wasm_modules: @modules.size, wasm_bytes: @bytes, mir_files: files, mir_file_bytes: bytes}
        end
      end

      def fetch(identity)
        @lock.synchronize do
          digest = @identities[identity]
          bytes = @modules.delete(digest)
          return unless bytes
          @hits += 1
          @modules[digest] = bytes
        end
      end

      def remember(identity, final, bytes)
        # The flags word is nonzero for a recently changed file. Do not
        # associate its inode with these bytes until a settled upload.
        settled = @transfer && identity == final && identity.unpack1("@40Q<").zero?
        digest = Digest::SHA256.digest(bytes) if settled
        @lock.synchronize do
          @uploads += 1
          return unless settled
          @bytes += bytes.bytesize unless @modules.delete(digest)
          @modules[digest] = bytes.freeze
          @identities[identity] = digest
          @identities.shift while @identities.size > 32
          while @modules.size > 8 || @bytes > (32 << 20)
            key, evicted = @modules.shift
            @bytes -= evicted.bytesize
            @identities.delete_if { |_, value| value == key }
          end
        end
      end

      def mir_hit
        @lock.synchronize { @mir_hits += 1 }
      end

      # Wardite publishes entries by rename. Never touch another child's
      # staging file. Trim completed entries by age after each worker.
      def trim
        @lock.synchronize do
          paths = Dir.glob(File.join(@directory, "*.mir2"))
          size = 0
          paths.sort_by { |path| File.mtime(path) }.reverse_each do |path|
            size += File.size(path)
            File.unlink(path) if size > (128 << 20)
          end
        end
      rescue SystemCallError
        # A cache eviction failure must not affect the guest's exit status.
      end

      def close
        @lock.synchronize do
          @modules.clear
          @identities.clear
          @bytes = 0
        end
        FileUtils.remove_entry(@directory) if @directory
      end
    end
  end
end
