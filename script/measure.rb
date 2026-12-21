# frozen_string_literal: true

require "json"
require "rbconfig"
require "time"
require "timeout"

# ./run prepares the images and executable before starting this driver.
runtime, guest, *command = ARGV
command[0] = RbConfig.ruby if command.first == "ruby"
path = runtime == "spinel" ? "build/#{guest}.log" : "build/#{runtime}-#{guest}.log"
MARKERS = {
  abi: "kw_abi_version=7",
  linux: "Linux version 7.3.8+",
  init: "Run /init as init process",
  prompt: "\e[6n", # KernelHost queues the input on this terminal query.
  uname: "\nLinux 7.3.8+ aarch64",
  echo: "\nSPINEL-PROBE-OK",
  poweroff: "reboot: Power down"
}.freeze
sample = { runtime: runtime, guest: guest, kwemu_jit: ENV["WARDITE_KWEMU_JIT"] == "1", started: Time.now.iso8601(6) }
$stdout.sync = true
puts "#{runtime} #{guest} (#{path})"

def monotonic
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def read_guest(reader, log, start, sample)
  output = +"".b
  loop do
    chunk = reader.readpartial(65_536)
    elapsed = (monotonic - start).round(6)
    log.write(chunk)
    output << chunk
    MARKERS.each do |key, marker|
      next if sample.key?(key) || !output.include?(marker)
      sample[key] = elapsed
      puts format("  %-8s %8.3f s", key, elapsed)
    end
  end
rescue EOFError
  output
end

output = File.open(path, "wb") do |log|
  log.sync = true
  IO.pipe do |reader, writer|
    start = monotonic
    pid = Process.spawn(*command, in: File::NULL, out: writer, err: [:child, :out], pgroup: true)
    writer.close
    begin
      Timeout.timeout(600) do
        transcript = read_guest(reader, log, start, sample)
        sample[:status] = Process.wait2(pid).last.exitstatus
        sample[:total] = (monotonic - start).round(6)
        transcript
      end
    rescue Timeout::Error
      Process.kill("KILL", -pid)
      Process.wait(pid)
      abort "#{guest} timed out. See #{path}"
    end
  end
end

output.delete!("\r")
expected = [
  /^\[host\] #{Regexp.escape(runtime)} Wardite 1\.4\.1, kw_abi_version=7$/,
  /^Linux 7\.3\.8\+ aarch64$/,
  /^SPINEL-PROBE-OK$/,
  /reboot: Power down/,
  /^\[host\] exit=0 switches=[1-9]\d* /
]
expected += if guest == "alpine"
  [/erofs \(device wda\): mounted/, /^3\.24\.4$/, /^uid=1000\(user\)/, /block_reads=[1-9]\d*$/]
else
  [/unkernel base shell/, /block_reads=0$/]
end

missing = expected.reject { |pattern| output.match?(pattern) }
missing.concat(MARKERS.keys - sample.keys)
unless sample[:status] == 0 && missing.empty?
  warn output.lines.last(15).join
  abort "#{guest} failed (exit #{sample[:status].inspect}). Missing #{missing.inspect}. See #{path}"
end

sample[:complete] = true
File.open("build/timings.jsonl", "a") { |file| file.puts JSON.generate(sample) }
puts format("%s %s OK — prompt %.3f s, uname latency %.3f s, total %.3f s",
  runtime, guest, sample[:prompt], sample[:uname] - sample[:prompt], sample[:total])
