# frozen_string_literal: true

require "zlib"

module Wardite
  module Unkernel
    class Disk
      attr_reader :size

      # Never truncate an existing file or follow a final symlink. Hold the
      # lock until the VM has stopped, including during initialization.
      def initialize(path, template, snapshot: nil)
        flags = File::RDWR | File::NOFOLLOW | File::NONBLOCK
        begin
          @file = File.open(path, flags | File::CREAT | File::EXCL, 0o600)
          fresh = true
        rescue Errno::EEXIST
          raise if snapshot
          @file = File.open(path, flags)
        end
        raise "not a regular disk image" unless @file.stat.file?
        raise "disk already in use" unless @file.flock(File::LOCK_EX | File::LOCK_NB)

        if snapshot
          require_relative "sparse_image"
          SparseImage.restore(snapshot, @file)
        elsif fresh
          expand(Zlib.gunzip(template))
        end
        @size = @file.size
        unless @size >= 4096 && @size % 512 == 0 && @file.pread(2, 1080) == "\x53\xef".b &&
               @file.pread(16, 1144).delete("\0") == "kwdata"
          raise "expected an ext4 image labelled kwdata"
        end
      rescue StandardError
        @file&.close
        File.unlink(path) if fresh && snapshot
        raise
      end

      def snapshot(output)
        require_relative "sparse_image"
        SparseImage.save(@file, output)
      end

      def close
        @file.close
      end

      # The bundled KWSPARS1 image only stores nonzero blocks.
      def expand(raw)
        magic, size, block, count = raw.unpack("a8Q<VV")
        unless magic == "KWSPARS1" && block == 4096 && count && raw.bytesize == 24 + count * (8 + block)
          raise "bad kwdata template"
        end
        indices = raw.unpack("@24Q<#{count}")
        raise "invalid block indices" unless indices.each_cons(2).all? { |a, b| a < b } &&
          indices.all? { |index| (index + 1) * block <= size }

        @file.truncate(size)
        indices.each_with_index do |index, i|
          data = raw.byteslice(24 + count * 8 + i * block, block)
          raise IOError, "short disk write" unless @file.pwrite(data, index * block) == block
        end
        @file.fsync
      end

      def request(packet)
        op, offset, length = packet.unpack("VQ<V")
        raise IOError, "invalid disk range" unless length && length <= 524288 && offset + length <= size
        case op
        when 0
          result = length.zero? ? "".b : @file.pread(length, offset)
          raise IOError, "short disk read" unless result.bytesize == length
          result
        when 1
          bytes = packet.byteslice(16..)
          raise IOError, "short disk write" unless bytes.bytesize == length && @file.pwrite(bytes, offset) == length
          "".b
        when 2
          @file.fsync
          "".b
        else
          raise IOError, "unknown disk operation"
        end
      end
    end
  end
end
