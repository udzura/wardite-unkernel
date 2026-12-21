# frozen_string_literal: true

require "wardite-unkernel"

# Loading the library must not boot a guest or depend on build/ or ARGV.
puts Wardite::Unkernel::VERSION
puts Wardite::Unkernel::Host.new(console: true).yield_once
