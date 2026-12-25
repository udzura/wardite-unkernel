# frozen_string_literal: true

module Wardite
  module Unkernel
    class WasiProgram
      private

      # kwwasi uses Linux asm-generic flags on the wire, including on arm64.
      # The guest handles cwd resolution, permissions and inherited FDs.
      def status_flags(flags)
        bits = 0
        bits |= 0x400 if flags & 1 != 0
        bits |= 0x800 if flags & 4 != 0
        if flags & 24 != 0
          bits |= 0x101000
        elsif flags & 2 != 0
          bits |= 0x1000
        end
        bits
      end

      def open_flags(lookup, oflags, rights, fdflags)
        flags = status_flags(fdflags)
        if oflags & 2 != 0
          flags |= 0x10000
        elsif rights & 64 != 0
          flags |= (rights & 2 != 0 ? 2 : 1)
        end
        flags |= 0x40 if oflags & 1 != 0
        flags |= 0x80 if oflags & 4 != 0
        flags |= 0x200 if oflags & 8 != 0
        flags |= 0x20000 if lookup & 1 == 0
        flags
      end

      def filetype(mode)
        case mode & 0o170000
        when 0o060000 then 1
        when 0o020000 then 2
        when 0o040000 then 3
        when 0o100000 then 4
        when 0o140000 then 6
        when 0o120000 then 7
        else 0
        end
      end

      # @rbs m: Wardite::Memory
      def fdstat(m, fd, dest)
        return 21 unless m.range?(dest, 24)
        err = request(23, [fd].pack("V"))
        return err unless err == 0
        return 29 unless @response.bytesize == 16
        mode, fl, tty, socket = @response.unpack("V4")
        type = filetype(mode)
        type = 5 if type == 6 && socket == 2
        flags = 0
        flags |= 1 if fl & 0x400 != 0
        flags |= 2 if fl & 0x1000 != 0
        flags |= 4 if fl & 0x800 != 0
        flags |= 16 if fl & 0x101000 == 0x101000
        all = (1 << 30) - 1
        # wasi-libc recognizes a tty by the absence of seek and tell rights.
        rights = tty == 0 ? all : all & ~36
        if type == 5 || type == 6
          rights = all = 0x3820004a
        end
        m.write_bytes(dest, [type, flags, 0, rights, all].pack("vvVQ<2"))
        0
      end

      # @rbs m: Wardite::Memory
      def filestat(m, op, payload, dest)
        return 21 unless m.range?(dest, 64)
        err = request(op, payload)
        return err unless err == 0
        return 29 unless @response.bytesize == 60
        type = filetype(@response.byteslice(56, 4).to_s.unpack1("V"))
        stat = @response.byteslice(0, 16).to_s + [type].pack("Q<") + @response.byteslice(16, 40).to_s
        m.write_bytes(dest, stat)
        0
      end

      # @rbs m: Wardite::Memory
      def scalar(m, op, payload, dest, size)
        return 21 unless m.range?(dest, size)
        err = request(op, payload)
        return err unless err == 0
        return 29 unless @response.bytesize == size
        m.write_bytes(dest, @response)
        0
      end

      # @rbs m: Wardite::Memory
      def copy_reply(m, op, payload, buf, len, out)
        return 21 unless m.range?(buf, len) && m.range?(out, 4)
        err = request(op, payload)
        return err unless err == 0
        n = [len, @response.bytesize].min
        m.write_bytes(buf, @response.byteslice(0, n).to_s)
        m.write_bytes(out, [n].pack("V"))
        0
      end

      # @rbs m: Wardite::Memory
      # @rbs a: Array[Integer]
      def files(name, m, a)
        fd = a[0]
        case name
        when :fd_prestat_get
          return 8 unless fd == @preopen
          return 21 unless m.range?(a[1], 8)
          m.write_bytes(a[1], [0, 1].pack("V2"))
          0
        when :fd_prestat_dir_name
          return 8 unless fd == @preopen
          return 37 if a[2] == 0
          return 21 unless m.range?(a[1], 1)
          m.write_bytes(a[1], "/")
          0
        when :fd_fdstat_get
          fdstat(m, fd, a[1])
        when :fd_filestat_get
          filestat(m, 22, [fd].pack("V"), a[1])
        when :fd_readdir
          n = [a[2], MAX_IO].min
          copy_reply(m, 27, [fd, n, a[3]].pack("V2Q<"), a[1], a[2], a[4])
        when :fd_tell
          scalar(m, 20, [fd, 1, 0].pack("V2Q<"), a[1], 8)
        when :fd_seek
          return 28 if a[2] > 2
          scalar(m, 20, [fd, a[2], a[1]].pack("V2Q<"), a[3], 8)
        when :path_open, :path_filestat_get
          return 21 unless m.range?(a[2], a[3])
          return 37 if a[3] > 4096
          path = m.read_bytes(a[2], a[3])
          if name == :path_open
            flags = open_flags(a[1], a[4], a[5], a[7])
            scalar(m, 25, [fd, flags].pack("V2") + path, a[8], 4)
          else
            flags = a[1] & 1 == 0 ? 0x100 : 0
            filestat(m, 26, [fd, flags].pack("V2") + path, a[4])
          end
        when :path_readlink
          return 21 unless m.range?(a[1], a[2])
          return 37 if a[2] > 4096
          copy_reply(m, 31, [fd].pack("V") + m.read_bytes(a[1], a[2]), a[3], a[4], a[5])
        else
          change_file(name, m, a)
        end
      end

      # @rbs m: Wardite::Memory
      # @rbs a: Array[Integer]
      def change_file(name, m, a)
        fd = a[0]
        case name
        when :fd_fdstat_set_flags
          return 28 if a[1] > 31
          request(24, [fd, status_flags(a[1])].pack("V2"))
        when :fd_filestat_set_size
          request(33, [fd, a[1]].pack("VQ<"))
        when :fd_sync, :fd_datasync
          request(34, [fd, name == :fd_datasync ? 1 : 0].pack("V2"))
        when :fd_renumber
          err = request(38, [fd, a[1]].pack("V2"))
          if err == 0
            if fd == @preopen
              @preopen = a[1]
            elsif a[1] == @preopen
              @preopen = -1
            end
          end
          err
        when :path_create_directory, :path_remove_directory, :path_unlink_file
          return 21 unless m.range?(a[1], a[2])
          return 37 if a[2] > 4096
          path = m.read_bytes(a[1], a[2])
          return request(28, [fd].pack("V") + path) if name == :path_create_directory
          flags = name == :path_remove_directory ? 0x200 : 0
          request(29, [fd, flags].pack("V2") + path)
        when :path_filestat_set_times
          return 21 unless m.range?(a[2], a[3])
          return 37 if a[3] > 4096
          return 44 if a[3] == 0
          flags = a[6]
          return 28 if flags > 15 || flags & 3 == 3 || flags & 12 == 12
          atime = flags & 2 != 0 ? -1 : (flags & 1 != 0 ? a[4] : -2)
          mtime = flags & 8 != 0 ? -1 : (flags & 4 != 0 ? a[5] : -2)
          lookup = a[1] & 1 == 0 ? 0x100 : 0
          request(35, [fd, lookup, atime, mtime].pack("V2Q<2") + m.read_bytes(a[2], a[3]))
        when :path_rename, :path_link, :path_symlink
          # All two-path requests end in two length-prefixed strings.
          if name == :path_rename
            op, i = 30, 1
            prefix = [fd, a[3]].pack("V2")
          elsif name == :path_link
            op, i = 36, 2
            prefix = [fd, a[4], a[1] & 1 == 0 ? 0 : 0x400].pack("V3")
          else
            op, i = 32, 0
            prefix = [a[2]].pack("V")
          end
          return 21 unless m.range?(a[i], a[i + 1]) && m.range?(a[i + 3], a[i + 4])
          return 37 if a[i + 1] > 4096 || a[i + 4] > 4096
          old = m.read_bytes(a[i], a[i + 1])
          path = m.read_bytes(a[i + 3], a[i + 4])
          request(op, prefix + [old.bytesize].pack("V") + old + [path.bytesize].pack("V") + path)
        else
          52 # ENOSYS
        end
      end
    end
  end
end
