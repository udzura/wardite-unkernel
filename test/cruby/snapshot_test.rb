# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require_relative "../../lib/wardite/unkernel"

class SnapshotTest < Minitest::Test
  Snapshot = Wardite::Unkernel::Snapshot
  Disk = Wardite::Unkernel::Disk
  Session = Wardite::Unkernel::Session

  def setup
    @dir = Dir.mktmpdir
    @path = File.join(@dir, "ready")
    @devices = {"guest" => "alpine", "data" => false, "net" => "false"}
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def save
    Snapshot.create(@path, @devices, {"hello" => 1}) { |io, _| io.write("memory") }
  end

  def test_failed_save_leaves_no_partial_snapshot
    assert_raises(IOError) do
      Snapshot.create(@path, @devices, {}) { |io, _| io.write("partial"); raise IOError }
    end
    assert_empty Dir.children(@dir)
    save
    assert_raises(Errno::EEXIST) { save }
    snapshot = Snapshot.new(@path)
    assert_equal({"hello" => 1}, snapshot.metadata)
    assert_equal "memory", snapshot.memory(&:read)
    File.write(File.join(@path, "memory.bin"), "bad")
    assert_raises(IOError) { snapshot.verify! }
  end

  def test_rejects_symlinks_and_device_mismatches
    save
    File.symlink(@path, "#{@path}-link")
    assert_raises(IOError) { Snapshot.new("#{@path}-link") }
    assert_raises(ArgumentError) { Session.new(commands: true, net: true, restore: @path).start }
    file = File.join(@path, "memory.bin")
    File.unlink(file)
    File.symlink("manifest.json", file)
    assert_raises(Errno::ELOOP) { Snapshot.new(@path).verify! }
  end

  def test_sparse_disk_is_reusable_and_independent
    data = "\0".b * 4096
    data[1080, 2] = "\x53\xef".b
    data[1144, 6] = "kwdata"
    size = 32 << 20
    template = Zlib.gzip(["KWSPARS1", size, 4096, 1, 0].pack("a8Q<VVQ<") + data)
    source = Disk.new(File.join(@dir, "source"), template)
    put = [1, size - 3, 3].pack("VQ<V")
    get = [0, size - 3, 3].pack("VQ<V")
    source.request(put + "old")
    Snapshot.create(@path, @devices.merge("data" => true), {}) do |memory, disk|
      memory.write("vm")
      File.open(disk, "wb") { |io| source.snapshot(io) }
    end
    source.request(put + "new")
    state = Snapshot.new(@path).verify!
    assert_operator File.size(File.join(@path, "disk.bin")), :<, size / 2
    restore = ->(path) { state.disk { |io| Disk.new(path, "", snapshot: io) } }
    a = restore.call(File.join(@dir, "one"))
    b = restore.call(File.join(@dir, "two"))
    assert_equal "old", a.request(get)
    a.request(put + "one")
    assert_equal %w[new one old], [source, a, b].map { |d| d.request(get) }
    assert_raises(Errno::EEXIST) { restore.call(File.join(@dir, "one")) }
    assert_equal "one", a.request(get)
    File.write(File.join(@path, "disk.bin"), "bad")
    assert_raises(IOError) { state.verify! }
  ensure
    [source, a, b].compact.each(&:close)
  end

  def test_retries_only_a_mismatched_packet_count_and_discards_failed_cuts
    session = Session.new(commands: true, timeout: 2)
    session.handle("S", [3, 32448].pack("V2"))
    requests = Queue.new
    session.instance_variable_set(:@replies, requests)
    worker = Thread.new do
      while (request = requests.pop)
        id = request.byteslice(5, 4)
        sequence = id.unpack1("V")
        session.handle("C", id + "cut-#{sequence}")
        # Only the second attempt agrees with the controller.
        session.handle("W", id + [sequence == 2 ? 0 : 1].pack("V"))
      end
    end
    session.instance_variable_set(:@thread, worker)
    assert_equal @path, session.snapshot(@path)
    assert_equal "cut-2", Snapshot.new(@path).memory(&:read)
    assert_raises(Wardite::Unkernel::Vsock::InFlight) { session.snapshot("#{@path}-busy") }
    assert_equal ["ready"], Dir.children(@dir)
    assert_equal 5, session.instance_variable_get(:@sequence)
  ensure
    requests&.close
    worker&.value
  end

  def test_rejects_bad_extents_without_leaving_a_disk
    header = ["WKDATA01", 4096].pack("a8Q<")
    path = File.join(@dir, "disk")
    [header, header + [4095, 2].pack("Q<V") + "xx", header + [0, 2].pack("Q<V") + "x"].each do |bad|
      assert_raises(IOError) { Disk.new(path, "", snapshot: StringIO.new(bad)) }
      refute File.exist?(path)
    end
  end
end
