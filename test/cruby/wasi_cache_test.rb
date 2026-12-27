# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/wasi_cache"
require_relative "../../lib/wardite/unkernel/kwwasi"

class WasiCacheTest < Minitest::Test
  include Wardite::Unkernel

  def setup
    @cache = WasiCache.new
  end

  def teardown
    @cache.close
    refute File.exist?(@cache.directory)
  end

  def key(ino, flags = 0)
    [8, 1, ino, 2, 3, flags].pack("Q<6")
  end

  def test_skip_transfer_only_on_stable_identity
    [[key(1, 1), key(1)], [key(2), key(3)], [key(4), key(4)]].each do |id, final|
      @cache.remember(id, final, "same")
    end
    assert_nil @cache.fetch(key(1))
    assert_nil @cache.fetch(key(1, 1))
    assert_nil @cache.fetch(key(2))
    assert_nil @cache.fetch(key(3))
    assert_equal "same", @cache.fetch(key(4))
    @cache.remember(key(5), key(5), "same")
    assert_equal 4, @cache.stats[:retained_bytes]
  end

  def test_cache_hit_runs_without_data_or_end
    @cache.remember(key(7), key(7), "12345678")
    sent = []
    link = KwWasi.new(-> (packet) { sent << packet }, cache: @cache)
    start = [3, 1, 0, 1].pack("V4") + key(7) + [2, 3].pack("Q<2") +
      [1].pack("V") + "a" + [3, 1].pack("V2") + "/"
    link.feed([1, start.bytesize].pack("V2") + start)
    link.serve do |received, wasm, _|
      assert_equal start, received
      assert_equal "12345678", wasm
      [0, ""]
    end
    assert_equal [4, 20, 0], sent.first.unpack("V3")
    assert_equal [3, 4, 0], sent.last.unpack("V3")
  end

  def test_memory_stats_separate_distinct_modules_from_published_files
    assert_equal({wasm_modules: 0, wasm_bytes: 0, mir_files: 0, mir_file_bytes: 0}, @cache.memory_stats)
    @cache.remember(key(1), key(1), "shared")
    @cache.remember(key(2), key(2), "shared")
    @cache.remember(key(3), key(3), "x")
    dir = @cache.directory
    File.write(File.join(dir, ".in-progress.tmp"), "pending")
    File.write(File.join(dir, "first.mir2"), "abcd")
    File.write(File.join(dir, "second.mir2"), "efghijk")
    File.symlink("first.mir2", File.join(dir, "link.mir2"))
    Dir.mkdir(File.join(dir, "directory.mir2"))
    counters = @cache.stats
    assert_equal({wasm_modules: 2, wasm_bytes: 7, mir_files: 2, mir_file_bytes: 11}, @cache.memory_stats)
    File.unlink(File.join(dir, "first.mir2"))
    assert_equal 7, @cache.memory_stats[:mir_file_bytes]
    assert_equal counters, @cache.stats
  end

  def test_trim_preserves_staging_files_and_the_newest_entry
    old, fresh, staging = %w[old.mir2 fresh.mir2 .wardite-in-progress.tmp].map do |name|
      File.join(@cache.directory, name)
    end
    File.write(old, "old")
    File.utime(0, 0, old)
    File.open(fresh, "w") { |io| io.truncate(128 << 20) }
    File.write(staging, "publishing")
    assert_equal (128 << 20) + 3, @cache.memory_stats[:mir_file_bytes]
    @cache.trim
    assert_equal 128 << 20, @cache.memory_stats[:mir_file_bytes]
    refute File.exist?(old)
    assert File.exist?(fresh)
    assert File.exist?(staging)
  end

  def test_mir_only_counts_uploads_without_retaining_guest_modules
    cache = WasiCache.new(transfer: false)
    cache.remember(key(7), key(7), "12345678")
    assert_nil cache.fetch(key(7))
    assert_equal 1, cache.stats[:uploads]
    assert_equal 0, cache.memory_stats[:wasm_bytes]
    assert File.directory?(cache.directory)
  ensure
    cache&.close
  end

  def test_transfer_only_never_opens_a_mir_directory
    cache = WasiCache.new(mir: false)
    cache.remember(key(7), key(7), "12345678")
    assert_equal "12345678", cache.fetch(key(7))
    assert_nil cache.directory
    assert_equal 0, cache.memory_stats[:mir_files]
  ensure
    cache&.close
  end

  def test_lru
    8.times { |i| @cache.remember(key(i), key(i), i.to_s) }
    assert_equal "0", @cache.fetch(key(0))
    assert_equal 8, @cache.memory_stats[:wasm_modules]
    @cache.remember(key(8), key(8), "8")
    assert_nil @cache.fetch(key(1))
    assert_equal "0", @cache.fetch(key(0))
    assert_equal 8, @cache.stats[:retained_bytes]
  end
end
