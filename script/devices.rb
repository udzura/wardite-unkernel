# frozen_string_literal: true

require "optparse"
require_relative "command_output"
require_relative "../lib/wardite/unkernel"

options = {}
if (i = ARGV.index("--exec"))
  command = ARGV.slice!(i..).drop(1)
end
parser = OptionParser.new do |o|
  o.banner = "usage: ./run [--runtime NAME] [base|alpine] [--data FILE] [--share DIR] [--net] [--wasi|--wasi-cache] [--display] [--pointer MODE] [--host-cursor] [--kwemu-jit] [--xkb-cache] [--console | --exec COMMAND ARG...]"
  o.on("--runtime NAME", %w[spinel cruby yjit]) { |s| options[:runtime] = s }
  o.on("--data FILE") { |s| options[:data] = s }
  o.on("--share DIR") { |s| options[:share] = s }
  o.on("--wasi-cache") { options[:wasi] = options[:wasi_cache] = true }
  o.on("--wasi") { options[:wasi] = true }
  o.on("--net") { options[:net] = true }
  o.on("--xkb-cache") { options[:xkb_cache] = true }
  o.on("--kwemu-jit") { options[:kwemu_jit] = true }
  o.on("--display") { options[:display] = true }
  o.on("--host-cursor") { options[:host_cursor] = true }
  o.on("--pointer MODE", %w[auto relative absolute both]) { |s| options[:pointer] = s.to_sym }
  o.on("--console") { options[:console] = true }
end
begin
  parser.parse!(ARGV)
  raise OptionParser::InvalidArgument if ARGV.length > 1 || (command && (command.empty? || options[:console]))
  options[:guest] = ARGV.first if ARGV.first
  if command
    result = Wardite::Unkernel.boot(**options) { |linux| linux.exec(*command) }
    CommandOutput.write(STDOUT, result.stdout)
    CommandOutput.write(STDERR, result.stderr)
    exit(result.exitstatus || 128 + result.termsig)
  end
  if options[:wasi] || options[:share] || options[:xkb_cache] || options[:host_cursor]
    options[:console] = true
    exit Wardite::Unkernel.boot(**options) { |linux| linux.wait }
  end
  exit Wardite::Unkernel::Session.new(**options).run
rescue OptionParser::ParseError, ArgumentError => e
  warn e.message, parser
  exit 2
end
