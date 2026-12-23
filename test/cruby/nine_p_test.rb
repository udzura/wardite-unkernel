# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../../lib/wardite/unkernel/nine_p"

class NinePTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @root = File.open(@dir)
    @server = Wardite::Unkernel::NineP.new(@root)
    reply = send_message(104, [1, -1, 0, 4, "host", 0].pack("V2v2a4V"))
    assert_equal 105, reply.getbyte(4)
  end

  def teardown
    @server.close(:exit)
    @root.close
    FileUtils.remove_entry(@dir)
  end

  def send_message(type, body)
    header = [7 + body.bytesize, type, 17].pack("VCv")
    assert_empty @server.feed(header)
    @server.feed(body)
  end

  def walk(name)
    send_message(110, [1, 2, 1, name.bytesize].pack("V2v2") + name)
  end

  def test_deny_parent_slash_symlink_and_special_files
    File.symlink("..", File.join(@dir, "link"))
    File.mkfifo(File.join(@dir, "pipe"))
    ["..", "a/b", "bad\0", "link", "pipe"].each do |name|
      assert_equal [7, 17, 13], walk(name).unpack("@4CvV")
    end
  end

  def test_missing_child_returns_enoent_without_closing_the_share
    assert_equal [7, 17, 2], walk("missing").unpack("@4CvV")
    File.write(File.join(@dir, "new"), "ok")
    assert_equal 111, walk("new").getbyte(4)
  end

  def test_restore_reopens_the_same_fid_and_rejects_a_replacement
    path = File.join(@dir, "file")
    File.write(path, "first")
    assert_equal 111, walk("file").getbyte(4)
    state = @server.snapshot
    @server.close(:exit)
    @server.restore(state)
    assert_equal "first", send_message(116, [2, 0, 5].pack("VQ<V")).byteslice(11..)
    @server.close(:exit)
    File.rename(path, path + ".old")
    File.write(path, "second")
    assert_raises(IOError) { @server.restore(state) }
    assert_empty @server.snapshot.fetch("handles")
    state.fetch("handles").last.last.replace([[".."].pack("m0")])
    assert_raises(Errno::EACCES) { @server.restore(state) }
  end

  def test_incomplete_message_prevents_snapshot
    @server.feed("x")
    assert_raises(IOError) { @server.snapshot }
  end

  def test_file_handle_survives_path_replacement
    path = File.join(@dir, "file")
    File.write(path, "first")
    assert_equal 111, walk("file").getbyte(4)
    File.rename(path, path + ".old")
    File.write(path, "second")
    assert_equal "first", send_message(116, [2, 0, 5].pack("VQ<V")).byteslice(11..)
    assert_equal [7, 17, 30], send_message(12, [2, 0o1000].pack("V2")).unpack("@4CvV")
    assert_equal [7, 17, 30], send_message(118, [2, 0, 1, 120].pack("VQ<VC")).unpack("@4CvV")
  end
end
