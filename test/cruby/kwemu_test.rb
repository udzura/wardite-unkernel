# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/kwemu"

class KwemuTest < Minitest::Test
  class Slot
    attr_reader :installed

    def replace_wasm(memory, offset, size, name)
      raise "bad module" if size.zero?
      @installed = [memory, offset, size, name]
    end

    def restore
      @installed = nil
    end
  end

  class Table
    attr_reader :slots

    def initialize
      @slots = []
    end

    def function_slot(index)
      @slots << [index, Slot.new]
      @slots.last.last
    end
  end

  def test_disabled
    jit = Wardite::Unkernel::Kwemu.new(false)
    assert_equal 0, jit.caps
    assert_equal(-1, jit.compile(nil, 0, 1, 1))
    assert_nil jit.free(1)
  end

  def test_replacement_and_failure_preserve_the_original_handle_until_free
    jit = Wardite::Unkernel::Kwemu.new(true)
    table = Table.new
    store = Struct.new(:memories, :tables).new([:memory], [table])
    assert_equal 19, jit.caps
    assert_equal 2, jit.compile(store, 0, 2, 3)
    assert_equal 2, jit.compile(store, 10, 4, 3)
    assert_equal 1, jit.active_slots
    capture_io { assert_equal(-1, jit.compile(store, 10, 0, 3)) }
    assert_equal [3], table.slots.map(&:first)
    slot = table.slots.first.last
    assert_equal [:memory, 10, 4, "f"], slot.installed
    2.times { jit.free(3) }
    assert_nil slot.installed
    assert_equal 0, jit.active_slots
    assert_equal [2, 1, 1], [jit.compiled, jit.failed, jit.freed]
  end
end
