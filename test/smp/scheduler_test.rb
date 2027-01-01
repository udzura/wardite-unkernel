# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/host"

class SchedulerTest < Minitest::Test
  class Guest
    Value = Struct.new(:value)
    attr_reader :discarded

    def initialize(host)
      @host = host
      @discarded = []
    end

    def task(name, args)
      Wardite::Efflorescence::Task.new(self, name, args)
    end

    def call_unboxed(name, args)
      if name == "_start"
        @host.switch_to([10, 20, 1, 0].map { |n| Value.new(n) })
        raise "resumed a migrated task"
      end
      raise "wrong fork" unless name == "ret_from_fork" && args == [10, 20]
      @host.drop_stack(10)
      @host.drop_stack(10)
      @host.finish(17)
    ensure
      @discarded << name
    end
  end

  def test_drop_a_parked_stack_on_its_own_host
    host = Wardite::Unkernel::Host.new
    guest = Guest.new(host)
    assert_equal 17, host.run(guest)
    assert_equal %w[_start ret_from_fork], guest.discarded
  end
end
