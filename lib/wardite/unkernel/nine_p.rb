# frozen_string_literal: true

require "fiddle"
require "stringio"

module Wardite
  module Unkernel
    # Read-only 9P2000.L subset for kwbox 9p. A fid holds an open descriptor,
    # never a pathname assembled from untrusted guest strings.
    class NineP
      PORT = 564
      MAX_SIZE = 131_072
      OPEN_AT = Fiddle::Function.new(Fiddle::Handle::DEFAULT["openat"],
        [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT], Fiddle::TYPE_INT)

      def initialize(root)
        @root = root
        @fids = {}
        @paths = {}
        @buffer = +"".b
        @size = MAX_SIZE
      end

      def close(_reason)
        @fids.each_value(&:close)
        @fids.clear
        @paths.clear
      end

      # A saved fid contains only components below the configured root.
      # A replacement inode must never silently take over an open handle.
      def snapshot
        raise IOError, "partial 9P request" unless @buffer.empty?
        handles = @fids.map do |fid, file|
          st = file.stat
          [fid, st.dev, st.ino, @paths.fetch(fid).map { |name| [name].pack("m0") }]
        end
        {"size" => @size, "handles" => handles}
      end

      def restore(state)
        @size = state.fetch("size")
        raise IOError, "invalid 9P message size" unless @size.between?(4096, MAX_SIZE)
        state.fetch("handles").each do |fid, dev, ino, encoded|
          path = encoded.map { |name| name.unpack1("m0") }
          file = @root.dup
          path.each do |name|
            next_file = child(file, name)
            file.close
            file = next_file
          end
          st = file.stat
          raise IOError, "shared file changed since snapshot" unless [st.dev, st.ino] == [dev, ino]
          remember(fid, file, path)
        rescue StandardError
          file&.close
          raise
        end
      rescue StandardError
        close(:exit)
        raise
      end

      def feed(bytes)
        @buffer << bytes
        replies = +"".b
        while @buffer.bytesize >= 7
          n, type, tag = @buffer.unpack("VCv")
          raise IOError, "invalid 9p message size" unless (7..@size).cover?(n)
          break if @buffer.bytesize < n
          @input = StringIO.new(@buffer.byteslice(7, n - 7))
          @buffer = @buffer.byteslice(n..)
          replies << reply(type, tag)
        end
        replies
      end

      private

      def reply(type, tag)
        begin
          data = request(type)
          type += 1
        rescue SystemCallError, ArgumentError, RangeError, EOFError, KeyError => e
          # Host errno values differ from Linux on macOS.
          errno = case e
                  when Errno::ENOENT then 2
                  when Errno::EACCES, Errno::ELOOP, Errno::EPERM then 13
                  when Errno::ENOTDIR then 20
                  when Errno::EROFS then 30
                  when Errno::EOPNOTSUPP then 95
                  when KeyError then 9
                  else 22
                  end
          type = 7 # Rlerror
          data = [errno].pack("V")
        end
        [7 + data.bytesize, type, tag].pack("VCv") + data
      end

      def read(n)
        data = @input.read(n)
        raise EOFError unless data&.bytesize == n
        data
      end

      def u32 = read(4).unpack1("V")
      def string = read(read(2).unpack1("v"))
      def encode(name) = [name.bytesize].pack("v") + name.b
      def qid(st) = [st.directory? ? 128 : 0, 0, st.ino].pack("CVQ<")

      def child(dir, name)
        raise Errno::EACCES if name.empty? || name == "." || name == ".." || name.include?("/") || name.include?("\0")
        raise Errno::ENOTDIR unless dir.stat.directory?
        fd = OPEN_AT.call(dir.fileno, name, File::RDONLY | File::NOFOLLOW | File::NONBLOCK | File::NOCTTY)
        if fd < 0
          # Fluxpinel does not map SystemCallError.new(message, errno)
          # to an Errno subclass. Keep host error numbers off the wire.
          case Fiddle.last_error
          when Errno::ENOENT::Errno then raise Errno::ENOENT
          when Errno::ENOTDIR::Errno then raise Errno::ENOTDIR
          else raise Errno::EACCES
          end
        end
        file = IO.new(fd, "rb")
        file.close_on_exec = true
        stat = file.stat
        unless stat.directory? || stat.file?
          file.close
          raise Errno::EACCES
        end
        file
      end

      def remember(fid, file, path)
        raise Errno::EMFILE if !@fids.key?(fid) && @fids.size >= 512
        @fids.delete(fid)&.close
        @fids[fid] = file
        @paths[fid] = path
      rescue StandardError
        file.close
        raise
      end

      def walk
        fid = u32
        file = @fids.fetch(fid).dup
        path = @paths.fetch(fid).dup
        newfid = u32
        count = read(2).unpack1("v")
        raise ArgumentError if count > 16
        qids = +"".b
        count.times do
          path << string
          next_file = child(file, path.last)
          file.close
          file = next_file
          qids << qid(file.stat)
        end
        remember(newfid, file, path)
        [count].pack("v") + qids
      rescue StandardError
        file&.close
        raise
      end

      def attributes(st)
        mode = st.directory? ? 0o40555 : (st.mode & 0o111).zero? ? 0o100444 : 0o100555
        result = [0x7ff].pack("Q<") + qid(st)
        result << [mode, 1000, 1000, st.nlink, 0, st.size, 4096, st.blocks].pack("V3Q<5")
        [st.atime, st.mtime, st.ctime].each { |t| result << [t.to_i, t.nsec].pack("Q<2") }
        result + "\0" * 32
      end

      def entries(file, offset, limit)
        raise Errno::ENOTDIR unless file.stat.directory?
        # dup shares the directory offset, so rewind before each enumeration.
        io = file.dup
        dir = Dir.for_fd(io.fileno)
        io.autoclose = false
        dir.rewind
        names = dir.children.sort
        data = +"".b
        (offset...names.length).each do |i|
          name = names[i]
          break if data.bytesize + 24 + name.bytesize > limit
          begin
            item = child(file, name)
            st = item.stat
            data << qid(st) << [i + 1, st.directory? ? 4 : 8].pack("Q<C") << encode(name)
          rescue SystemCallError
            # Omit symlinks, special files and entries removed on the host.
          ensure
            item&.close
          end
        end
        data
      ensure
        dir&.close
      end

      def request(type)
        case type
        when 100 # version
          close(:reset)
          @size = u32.clamp(4096, MAX_SIZE)
          [@size].pack("V") + encode(string == "9P2000.L" ? "9P2000.L" : "unknown")
        when 104 # attach
          fid = u32
          u32 # afid
          string # uname
          raise Errno::ENOENT unless string == "host"
          remember(fid, @root.dup, [])
          qid(@root.stat)
        when 110 then walk
        when 108 then "".b # flush, all preceding replies have completed
        when 120
          fid = u32
          @paths.delete(fid)
          @fids.delete(fid)&.close
          "".b
        when 8 # statfs
          @fids.fetch(u32)
          [0x01021997, 4096, 0, 0, 0, 0, 0, 0, 255].pack("V2Q<6V")
        when 12 # lopen
          file = @fids.fetch(u32)
          raise Errno::EROFS unless (u32 & 0o3103).zero?
          qid(file.stat) + [0].pack("V")
        when 24 then attributes(@fids.fetch(u32).stat)
        when 40, 116 # readdir, read
          file = @fids.fetch(u32)
          offset = read(8).unpack1("Q<")
          count = [u32, @size - 11].min
          if type == 40
            data = entries(file, offset, count)
          else
            raise Errno::EISDIR unless file.stat.file?
            data = offset >= file.stat.size || count.zero? ? "".b : file.pread(count, offset)
          end
          [data.bytesize].pack("V") + data
        when 14, 16, 18, 20, 26, 32, 70, 72, 74, 76, 118, 122
          raise Errno::EROFS
        else
          raise Errno::EOPNOTSUPP
        end
      end
    end
  end
end
