# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/wasi_program"

class WasiFilesTest < Minitest::Test
  class Program < Wardite::Unkernel::WasiProgram
    attr_reader :last
    attr_accessor :reply, :error

    def request(op, payload)
      @last = [op, payload]
      @response = reply
      error || 0
    end
  end

  def setup
    @program = Program.new
    @memory = "\0".b * 256
  end

  def range?(start, len) = start >= 0 && len >= 0 && start + len <= @memory.size
  def write_bytes(start, data) = @memory[start, data.bytesize] = data
  def read_bytes(start, len) = @memory.byteslice(start, len)

  def call(name, *args)
    @program.send(:dispatch, name, self, args)
  end

  def test_guest_path_and_wasi_result
    write_bytes(0, "proc/net/tcp")
    @program.reply = [7].pack("V")
    assert_equal 0, call(:path_open, 3, 1, 0, 12, 0, 2, 0, 0, 48)
    assert_equal [25, [3, 0].pack("V2") + "proc/net/tcp"], @program.last
    assert_equal 7, read_bytes(48, 4).unpack1("V")
    @program.error = 44
    assert_equal 44, call(:path_open, 3, 0, 0, 12, 2, 2, 0, 0, 48)
    assert_equal 0x30000, @program.last.last.unpack1("@4V")
  end

  def test_preopen_and_close
    assert_equal 0, call(:fd_prestat_get, 3, 0)
    assert_equal [0, 1], read_bytes(0, 8).unpack("V2")
    assert_equal 0, call(:fd_prestat_dir_name, 3, 8, 1)
    assert_equal "/", read_bytes(8, 1)
    assert_equal 0, call(:fd_close, 3)
    assert_equal 8, call(:fd_prestat_get, 3, 0)
  end

  def test_filestat_layout_and_short_reply
    @program.reply = [1, 2, 3, 4, 5, 6, 7, 0o040755].pack("Q<7V")
    assert_equal 0, call(:fd_filestat_get, 3, 16)
    assert_equal [1, 2, 3, 3, 4, 5, 6, 7], read_bytes(16, 64).unpack("Q<8")
    @program.reply = "short"
    assert_equal 29, call(:fd_filestat_get, 3, 16)
  end

  def test_bounds_checked_before_side_effects
    assert_equal 21, call(:path_open, 3, 0, 0, 1, 1, 64, 0, 0, 254)
    assert_equal 21, call(:fd_readdir, 3, 0, 2000, 0, 32)
    assert_nil @program.last
  end

  def test_two_path_requests
    write_bytes(0, "abcxyz")
    pair = [3].pack("V") + "abc" + [3].pack("V") + "xyz"
    assert_equal 0, call(:path_rename, 3, 0, 3, 4, 3, 3)
    assert_equal [30, [3, 4].pack("V2") + pair], @program.last
    assert_equal 0, call(:path_symlink, 0, 3, 4, 3, 3)
    assert_equal [32, [4].pack("V") + pair], @program.last
    assert_equal 0, call(:path_link, 3, 1, 0, 3, 4, 3, 3)
    assert_equal [36, [3, 4, 0x400].pack("V3") + pair], @program.last
  end

  def test_renumber_moves_preopen_only_on_success
    @program.error = 8
    assert_equal 8, call(:fd_renumber, 3, 7)
    assert_equal 0, call(:fd_prestat_get, 3, 0)
    @program.error = 0
    assert_equal 0, call(:fd_renumber, 3, 7)
    assert_equal 8, call(:fd_prestat_get, 3, 0)
    assert_equal 0, call(:fd_prestat_get, 7, 0)
  end

  def read_u8(pos) = @memory.getbyte(pos)
  def read_u32(pos) = read_bytes(pos, 4).unpack1("V")

  def test_clock_and_fd_poll
    write_bytes(0, [1, 0, 1, 1000001].pack("Q<Cx7Vx4Q<"))
    write_bytes(48, [2, 1, 7].pack("Q<Cx7V"))
    @program.reply = [0].pack("V")
    assert_equal 0, call(:poll_oneoff, 0, 128, 2, 244)
    assert_equal [37, [2, 1, 7, 1].pack("V4")], @program.last
    assert_equal 1, read_u32(244)
    assert_equal [1, 0, 0], read_bytes(128, 32).unpack("Q<vC")
    @program.reply = [0x11].pack("V")
    assert_equal 0, call(:poll_oneoff, 0, 128, 2, 244)
    assert_equal [2, 0, 1, 1], read_bytes(128, 32).unpack("Q<vCx13v")
    assert_equal 28, call(:poll_oneoff, 0, 128, 0, 244)
    assert_equal 21, call(:poll_oneoff, 0, 250, 1, 244)
  end

  def test_positioned_io_preserves_offset
    write_bytes(16, [32, 4].pack("V2"))
    @program.reply = "data"
    assert_equal 0, call(:fd_pread, 7, 16, 1, 1 << 36, 0)
    assert_equal [17, [7, 4, 1 << 36].pack("V2Q<")], @program.last
    assert_equal "data", read_bytes(32, 4)
    @program.reply = [4].pack("V")
    assert_equal 0, call(:fd_pwrite, 8, 16, 1, 1 << 37, 0)
    assert_equal [19, [8, 1 << 37].pack("VQ<") + "data"], @program.last
  end
end
