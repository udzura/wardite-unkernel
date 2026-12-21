# frozen_string_literal: true

require "optparse"
require_relative "../lib/wardite/unkernel/session"

options = {}
parser = OptionParser.new do |o|
  o.banner = "usage: ./run [--runtime NAME] [base|alpine] --data FILE [--console]"
  o.on("--runtime NAME", %w[spinel cruby yjit]) { |s| options[:runtime] = s }
  o.on("--data FILE") { |s| options[:data] = s }
  o.on("--console") { options[:console] = true }
end
begin
  parser.parse!(ARGV)
  raise OptionParser::InvalidArgument unless ARGV.length <= 1 && options[:data]
  options[:guest] = ARGV.first if ARGV.first
  exit Wardite::Unkernel::Session.new(**options).run
rescue OptionParser::ParseError, ArgumentError => e
  warn e.message, parser
  exit 2
end
