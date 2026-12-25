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

  def test_trim_preserves_staging_files_and_the_newest_entry
    old, fresh, staging = %w[old.mir2 fresh.mir2 .wardite-in-progress.tmp].map do |name|
      File.join(@cache.directory, name)
    end
    File.write(old, "old")
    File.utime(0, 0, old)
    File.open(fresh, "w") { |io| io.truncate(128 << 20) }
    File.write(staging, "publishing")
    @cache.trim
    refute File.exist?(old)
    assert File.exist?(fresh)
    assert File.exist?(staging)
  end

  def test_lru
    8.times { |i| @cache.remember(key(i), key(i), i.to_s) }
    assert_equal "0", @cache.fetch(key(0))
    @cache.remember(key(8), key(8), "8")
    assert_nil @cache.fetch(key(1))
    assert_equal "0", @cache.fetch(key(0))
    assert_equal 8, @cache.stats[:retained_bytes]
  end
end
