# frozen_string_literal: true

module Wardite
  module Unkernel
    # Copy only allocated extents of the 4 GiB kwdata image. Each record
    # has an offset and a bounded payload. The final record ends at EOF.
    module SparseImage
      CHUNK = 1 << 20

      def self.save(file, output)
        size = file.size
        output.write("WKDATA01", [size].pack("Q<"))
        pos = 0
        while pos < size
          begin
            begin
              start = seek(file, pos, :data)
            rescue Errno::ENXIO
              break # No data after the last hole.
            end
            stop = seek(file, start, :hole)
          rescue Errno::EINVAL, Errno::ENOTSUP
            start, stop = pos, size
          end
          raise IOError, "invalid disk extent" unless pos <= start && start < stop && stop <= size
          pos = start
          while pos < stop
            length = [CHUNK, stop - pos].min
            data = file.pread(length, pos)
            raise IOError, "short disk read" unless data.bytesize == length
            output.write([pos, length].pack("Q<V"), data) unless data.count("\0") == length
            pos += length
          end
        end
        output.write([size, 0].pack("Q<V"))
      end

      def self.restore(input, file)
        magic, size = input.read(16).to_s.unpack("a8Q<")
        raise IOError, "invalid snapshot disk" unless magic == "WKDATA01" && size && size >= 4096 && size % 512 == 0
        file.truncate(size)
        pos = 0
        loop do
          offset, length = input.read(12).to_s.unpack("Q<V")
          break if offset == size && length == 0 && input.read(1).nil?
          unless length && length.between?(1, CHUNK) && offset >= pos && offset + length <= size
            raise IOError, "invalid snapshot disk extent"
          end
          data = input.read(length)
          unless data&.bytesize == length && file.pwrite(data, offset) == length
            raise IOError, "short snapshot disk extent"
          end
          pos = offset + length
        end
        file.fsync
      end

      if defined?(IO::SEEK_DATA) && defined?(IO::SEEK_HOLE)
        def self.seek(file, pos, kind)
          file.sysseek(pos, kind == :data ? IO::SEEK_DATA : IO::SEEK_HOLE)
        end
      elsif RUBY_PLATFORM.match?(/darwin|linux/)
        # Fluxpinel does not expose SEEK_DATA / SEEK_HOLE through IO.
        require "fiddle"
        SEEK = Fiddle::Function.new(Fiddle::Handle::DEFAULT["lseek"],
          [Fiddle::TYPE_INT, Fiddle::TYPE_LONG_LONG, Fiddle::TYPE_INT], Fiddle::TYPE_LONG_LONG)
        WHENCE = RUBY_PLATFORM.include?("darwin") ? {data: 4, hole: 3} : {data: 3, hole: 4}

        def self.seek(file, pos, kind)
          result = SEEK.call(file.fileno, pos, WHENCE.fetch(kind))
          return result if result >= 0
          case Fiddle.last_error
          when Errno::ENXIO::Errno then raise Errno::ENXIO
          when Errno::EINVAL::Errno, Errno::ENOTSUP::Errno then raise Errno::EINVAL
          else raise IOError, "seeking disk extents failed"
          end
        end
      else
        def self.seek(_file, _pos, _kind)
          raise Errno::EINVAL
        end
      end
    end
  end
end
