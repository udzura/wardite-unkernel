# frozen_string_literal: true

require_relative "wardite-unkernel"
require_relative "lib/wardite/unkernel/wasi_program"

if ARGV[0] == "--wasi-worker"
  Wardite::Unkernel::WasiProgram.new.run
  exit 0
end

unless RUBY_ENGINE == "spinel"
  abort "Use CRuby or Spinel" unless RUBY_ENGINE == "ruby"
  if ENV["WARDITE_UNKERNEL_RUNTIME"] == "yjit" && !(defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?)
    abort "YJIT is unavailable. Use a CRuby build with YJIT support."
  end
end

console = ARGV[1] == "--console"
commands = ENV["WARDITE_UNKERNEL_EXEC"] == "1"
input = if console || commands
  ""
elsif ARGV[0] == "alpine"
  "uname -srm\ncat /etc/alpine-release\nid\necho SPINEL-PROBE-OK\nsudo poweroff -f\n"
else
  "uname -srm\necho SPINEL-PROBE-OK\npoweroff -f\n"
end

host = Wardite::Unkernel::Host.new(
  alpine_path: ARGV[0] == "alpine" ? "build/alpine.erofs" : "",
  console: console, input: input,
  devices: ENV["WARDITE_UNKERNEL_DEVICES"].to_s,
  commands: commands,
  idle_gc: ENV["WARDITE_UNKERNEL_IDLE_GC"] == "1",
  kwemu_jit: ENV["WARDITE_KWEMU_JIT"] == "1",
  verbose: true
)
exit host.boot("build/unkernel.wasm")
