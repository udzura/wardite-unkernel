# frozen_string_literal: true

require "tmpdir"
require_relative "../lib/wardite/unkernel"

# Common checks for serial commands in a fresh, trusted Alpine guest.
module WasiBenchmark
  module_function

  def boot_options(unspin)
    options = {wasi: true}
    return options unless unspin

    require File.join(unspin, "lib/unspin/vm")
    ENV.update(Unspin::VM.environment)
    kernel = Unspin::VM.prepare { |message| warn message }
    options[:host_command] = Unspin::VM.host_command(kernel, "profile")
    options[:wasi_command] = [Unspin::VM::BINARY, "--wasi-worker"]
    options
  end

  def compile(sources, targets: {"wasm" => "wasm32-wasi"})
    bytes = {}
    Dir.mktmpdir do |dir|
      sources.each do |source|
        file = File.expand_path("../test/wasi/#{source}.c", __dir__)
        targets.each do |ext, target|
          name = "#{source}.#{ext}"
          path = File.join(dir, name)
          system("zig", "cc", "-target", target, "-mcpu=generic", "-O2", "-fno-vectorize",
                 "-fno-slp-vectorize", "-s", "-static", file, "-o", path, exception: true)
          bytes[name] = File.binread(path)
        end
      end
    end
    bytes
  end

  def install(vm, programs)
    programs.each do |name, bytes|
      r = vm.exec("sh", "-ec", 'cat >"$1"; chmod 700 "$1"', "install", "/tmp/#{name}", stdin: bytes)
      raise "install #{name}: #{r.stderr}" unless r.success?
    end
    # kwwasi bypasses file identities that have changed very recently.
    raise "sleep failed" unless vm.exec("sleep", "3").success?
  end

  def valid_proc?(stdout)
    return false unless stdout.match?(/\A\d+( \d+){6}\n\z/)
    _, _, total, used, devices = stdout.split.map(&:to_i)
    total.positive? && used <= total && devices.positive?
  end

  def check_cache(vm, before, mode, trial)
    transfer = trial.positive? && %i[transfer both].include?(mode)
    mir = trial.positive? && %i[mir both].include?(mode)
    if before
      after = vm.wasi_cache_stats
      diff = %i[uploads transfer_hits mir_hits].map { |key| after.fetch(key) - before.fetch(key) }
      raise "unexpected cache counters #{diff}" unless diff == [transfer ? 0 : 1, transfer ? 1 : 0, mir ? 1 : 0]
    elsif mode != :none
      raise "missing cache counters"
    end
    [transfer, mir]
  end

  def measure(vm, programs, workload, command_line, round:, trial:, mode:, profiling:)
    file, *args = command_line
    command = ["/tmp/#{file}", *args]
    before = vm.wasi_cache_stats
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
    result = vm.exec(*command)
    stop = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
    raise "#{workload}: #{result.inspect}" unless result.success? && result.stderr.empty? && yield(result.stdout)

    row = {round: round, cache: mode, profiled: profiling, workload: workload, trial: trial,
           bytes: programs.fetch(file).bytesize, elapsed_ns: stop - start}
    return row if file.end_with?(".elf")

    hits = check_cache(vm, before, mode, trial)
    trace = vm.wasi_last_profile
    unless profiling
      raise "unexpected profile" if trace
      return row
    end
    raise "missing or stale profile" unless trace && trace[:complete] && trace[:status] == 0 &&
      trace[:connected_ns] >= start && trace[:finished_ns] <= stop && trace[:wasm_bytes] == row[:bytes]
    raise "unexpected cache flags" unless trace.values_at(:transfer_hit, :mir_hit) == hits
    pre = trace[:connected_ns] - start
    post = stop - trace[:finished_ns]
    raise "inconsistent timing" unless pre + trace[:phases_ns].values.sum + post == row[:elapsed_ns]

    row.merge(pre_connect_ns: pre, post_exit_ns: post, profile: trace)
  end
end
