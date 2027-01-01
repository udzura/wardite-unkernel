# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/smp_host"

class SmpHostTest < Minitest::Test
  Host = Wardite::Unkernel::SmpHost

  def test_rejects_unsupported_modes_before_opening_the_kernel
    error = assert_raises(RuntimeError) { Host.new(devices: "restore").boot("missing") }
    assert_match(/restore/, error.message)
    error = assert_raises(RuntimeError) { Host.new(kwemu_jit: true).boot("missing") }
    assert_match(/JIT/, error.message)
  end

  def test_secondary_requires_initialized_shared_memory
    host = Host.new
    assert_equal(-38, host.start_cpu(0, 1))
    assert_equal(-38, host.start_cpu(2, 1))
    error = assert_raises(RuntimeError) { host.start_cpu(1, 1) }
    assert_match(/not initialized/, error.message)
  end

  def test_secondary_exit_returns_to_the_primary_scheduler
    interrupts = Wardite::Unkernel::Interrupts.new
    host = Host.new
    host.instance_variable_set(:@interrupts, interrupts)
    interrupts.finish(0)
    task = Fiber.new { host.wait_for_events([], 0) }
    assert_equal 0, task.resume
    assert host.instance_variable_get(:@finished)
    assert_equal 0, host.instance_variable_get(:@status)
  ensure
    interrupts.close
  end
end
