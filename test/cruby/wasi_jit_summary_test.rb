# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"

class WasiJitSummaryTest < Minitest::Test
  def matrix
    rows = []
    %w[transfer both].product([false, true]).each do |cache, jit|
      row = {workload: "sum", bytes: 32, cache: cache, jit: jit, jit_code_bytes: jit ? 64 : 0,
             mir_hit: cache == "both", trial: 1, round: 1, profiled: false}
      rows << row.merge(native_exits: jit ? {"loop" => 3} : {})
      # Per-VM medians are 2 and 12. The pooled median would be 11.
      [[1, 2, 100], [10, 12, 13]].each_with_index do |times, round|
        times.each_with_index do |ms, trial|
          sample = row.merge(round: round + 1, trial: trial + 1, elapsed_ns: ms * 1_000_000)
          rows << sample
          rows << sample.merge(profiled: true, elapsed_ns: 50_000_000,
                               profile: {phases_ns: {execute: 6_000_000}, requests: {}})
        end
      end
    end
    rows
  end

  def summarize(rows)
    file = File.expand_path("../../script/summarize-wasi-jit", __dir__)
    Open3.capture3(RbConfig.ruby, file, stdin_data: rows.map(&:to_json).join("\n"))
  end

  def test_separate_trace_and_equal_vm_weights
    out, err, status = summarize(matrix)
    assert status.success?, err
    header, *lines = out.lines.map { |s| s.chomp.split("\t") }
    assert_equal 4, lines.size
    stats = header.zip(lines.last).to_h
    assert_equal %w[true true 2 6 7.0 6.0 - 64 3],
                 stats.values_at(*%w[mir_cache jit rounds n_per_arm wall_ms execute_ms peak_MiB jit_bytes native_exits])
  end

  def test_incomplete_or_mismatched_samples
    rows = matrix
    [rows.drop(1), rows.drop(2), rows[0...-1], rows + [rows.last],
     rows.reject { |r| r[:jit] }, rows + [rows.first]].each do |bad|
      refute summarize(bad).last.success?
    end
    rows.last[:mir_hit] = false
    refute summarize(rows).last.success?
  end
end
