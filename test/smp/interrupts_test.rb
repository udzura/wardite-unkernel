# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel/interrupts"
require_relative "../../lib/wardite/unkernel/devices"

class InterruptsTest < Minitest::Test
  Site = Wardite::Efflorescence::AtomicSite
  IRQ = 256

  def setup
    @interrupts = Wardite::Unkernel::Interrupts.new
    @interrupts.irq = IRQ
    @memory = Wardite::Unkernel::SmpMemory.new(1, @interrupts)
    @access = Wardite::Efflorescence::StoreAccess.new(Struct.new(:memories).new([@memory]))
    @notify = Site.new(Site::NOTIFY, 0, 0, [0, 1])
  end

  def teardown
    @interrupts.close
  end

  def test_notify_before_select_is_not_lost_or_counted_as_a_wasm_waiter
    @access.atomic(@notify, [IRQ + 4, 1])
    @access.atomic(@notify, [IRQ, 0])
    refute @interrupts.wait_for_events([], 0)
    2.times { assert_equal 0, @access.atomic(@notify, [IRQ, 1]) }
    assert @interrupts.wait_for_events([], 0)
    refute @interrupts.wait_for_events([], 0)
  end

  def test_other_cpu_can_wake_an_idle_host
    worker = Thread.new { @access.atomic(@notify, [IRQ, 1]) }
    assert @interrupts.wait_for_events([], 2)
    worker.value
    assert_nil @interrupts.exit_status
    @interrupts.finish(0)
    assert @interrupts.wait_for_events([], 0)
    assert_equal 0, @interrupts.exit_status
  end

  def test_device_readiness_is_preserved
    IO.pipe do |input, output|
      output.write("D")
      assert @interrupts.wait_for_events([input], 0)
      assert_equal "D", input.read(1)
      refute @interrupts.wait_for_events([input], 0)
    end
  end

  def test_raising_device_irq_preserves_ipi_bits
    link = Wardite::Unkernel::DeviceLink.allocate
    link.irq, link.irq_access = IRQ, @access
    @access.atomic(Site.new(Site::OR, 0, 0, [0, 1]), [IRQ, 1 << 26])
    link.raise_irq(@memory, 8)
    assert_equal (1 << 26) | (1 << 8), @memory.read_u32(IRQ)
  end
end
