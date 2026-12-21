# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../../lib/wardite/unkernel/disk"

class DiskTest < Minitest::Test
  Disk = Wardite::Unkernel::Disk

  def setup
    @dir = Dir.mktmpdir
    @path = File.join(@dir, "data")
    block = "\0".b * 4096
    block[1080, 2] = "\x53\xef".b
    block[1144, 6] = "kwdata"
    @template = Zlib.gzip(["KWSPARS1", 16384, 4096, 1, 0].pack("a8Q<VVQ<") + block)
  end

  def teardown
    @disk&.close
    FileUtils.remove_entry(@dir)
  end

  def test_create_lock_flush_and_reopen
    @disk = Disk.new(@path, @template)
    assert_equal 16384, @disk.size
    assert_raises(RuntimeError) { Disk.new(@path, @template) }
    @disk.request([1, 8192, 4].pack("VQ<V") + "test")
    @disk.request([2, 0, 0].pack("VQ<V"))
    @disk.close
    @disk = Disk.new(@path, "")
    assert_equal "test", @disk.request([0, 8192, 4].pack("VQ<V"))
    assert_raises(IOError) { @disk.request([1, 16383, 4].pack("VQ<V") + "test") }
    assert_equal 16384, File.size(@path)
  end

  def test_refuse_non_disk_without_modifying_it
    File.write(@path, "existing file")
    assert_raises(RuntimeError) { Disk.new(@path, @template) }
    assert_equal "existing file", File.read(@path)
    File.symlink(@path, "#{@path}.link")
    assert_raises(Errno::ELOOP) { Disk.new("#{@path}.link", @template) }
  end
end
