# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require_relative "../../script/wasi_benchmark"

class WasiBenchmarkTest < Minitest::Test
  def test_cold_unspin_prepare_can_report_progress
    Dir.mktmpdir do |dir|
      lib = File.join(dir, "lib/unspin")
      FileUtils.mkdir_p(lib)
      File.write(File.join(lib, "vm.rb"), <<~'VM')
        module Unspin
          module VM
            BINARY = "vm"
            def self.environment = {}
            def self.host_command(kernel, name) = [BINARY, kernel, name]
            def self.prepare
              yield "preparing"
              "kernel.wmir"
            end
          end
        end
      VM
      script = File.expand_path("../../script/wasi_benchmark", __dir__)
      program = <<~'CODE'
        options = WasiBenchmark.boot_options(ARGV.fetch(0))
        abort unless options[:host_command] == ["vm", "kernel.wmir", "profile"]
        abort unless options[:wasi_command] == ["vm", "--wasi-worker"]
      CODE
      out, err, status = Open3.capture3(RbConfig.ruby, "-r#{script}", "-e", program, dir)
      assert status.success?, err
      assert_empty out
      assert_equal "preparing\n", err
    end
  end

  def test_transfer_hits_do_not_count_as_mir_hits
    before = {uploads: 1, transfer_hits: 0, mir_hits: 0}
    vm = Struct.new(:wasi_cache_stats).new(before.merge(transfer_hits: 1))
    assert_equal [true, false], WasiBenchmark.check_cache(vm, before, :transfer, 1)
    assert_raises(RuntimeError) { WasiBenchmark.check_cache(vm, before, :both, 1) }
    assert_raises(RuntimeError) { WasiBenchmark.check_cache(vm, before, :transfer, 0) }
    vm.wasi_cache_stats[:mir_hits] = 1
    assert_equal [true, true], WasiBenchmark.check_cache(vm, before, :both, 1)
  end
end
