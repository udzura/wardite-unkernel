# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/idle_gc"

class IdleGCTest < Minitest::Test
  class Policy < Wardite::Unkernel::IdleGC
    attr_accessor :scheduled, :duration_ms
    attr_reader :calls

    def full_runs = @scheduled.to_i + @calls.to_i

    def collect(start)
      @calls = @calls.to_i + 1
      @state.monotonic += duration_ms.to_i * 1_000_000
      super
    end
  end

  def setup
    @clock = Struct.new(:monotonic).new(0)
    @idle = Policy.new(@clock, false)
  end

  def wait(ms, readers = [])
    previous = @idle.calls
    timeout = @idle.before_wait(ms / 1000.0, readers)
    @clock.monotonic += ms * 1_000_000
    assert_in_delta ms / 1000.0, timeout
    @idle.calls != previous
  end

  def test_quiet_period_and_timer_budget
    refute wait(499)
    refute wait(100)
    refute wait(44)
    assert wait(45)
    refute wait(6000)
    refute wait(100)
    @idle.activity
    refute wait(500)
    assert wait(100)
  end

  def test_time_spent_running_the_guest_is_not_idle
    refute wait(500)
    @clock.monotonic += 50_000_000
    refute wait(500)
    @clock.monotonic += 49_000_000
    assert wait(100)
  end

  def test_cooldown_after_idle_and_scheduled_gc
    refute wait(500)
    assert wait(100)
    @idle.activity
    refute wait(500)
    refute wait(4400)
    @idle.scheduled = 1
    refute wait(4900)
    refute wait(100)
    assert wait(100)
  end

  def test_readable_input_takes_precedence
    refute wait(500)
    IO.pipe do |reader, writer|
      writer.write("x")
      refute wait(100, [reader])
      assert_equal "x", reader.read(1)
    end
  end

  def test_elapsed_time_is_deducted_and_clamped
    [20, 120].each do |elapsed|
      @idle.activity
      @clock.monotonic += 6_000_000_000
      refute wait(500)
      @idle.duration_ms = elapsed
      assert_in_delta [100 - elapsed, 0].max / 1000.0, @idle.before_wait(0.1, [])
    end
  end
end
