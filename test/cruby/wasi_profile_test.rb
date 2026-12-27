# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel"
require_relative "../../lib/wardite/unkernel/wasi_server"
require_relative "../../lib/wardite/unkernel/wasi_profile"

class WasiProfileTest < Minitest::Test
  include Wardite::Unkernel

  def profile
    p = WasiProfile.new
    p.module_ready(WasiProfile.now, 42, true)
    p.mark(:validate)
    p.mark(:spawn)
    p
  end

  def test_measurements_are_per_invocation_and_exclude_payloads
    trace = profile
    %w[PB PD PR].each { |tag| trace.checkpoint(tag) }
    link = Object.new
    link.define_singleton_method(:exchange) { |_op, payload| [payload.empty? ? 2 : 0].pack("V") }
    assert_equal [0].pack("V"), trace.exchange(link, 25, "private")
    trace.exchange(link, 25, "")
    trace.exchange(link, 16, "request")
    trace.mir_hit!
    trace.checkpoint("PX")
    trace.worker_exit
    sample = trace.finish(7)
    assert sample[:complete]
    assert_equal 7, sample[:status]
    assert sample[:transfer_hit]
    assert sample[:mir_hit]
    assert_equal 42, sample[:wasm_bytes]
    refute_includes sample.inspect, "private"
    row = sample[:requests].fetch(:openat)
    assert_equal [2, 7, 8, 1], row.values_at(:count, :request_bytes, :reply_bytes, :errors)
    assert_equal 1, sample[:requests][:read][:count]
    assert_operator sample[:phases_ns][:execute], :>=, sample[:requests].values.sum { |r| r[:wait_ns] }
    assert_equal sample[:finished_ns] - sample[:connected_ns], sample[:phases_ns].values.sum
    assert_raises(FrozenError) { row.clear }
    assert_raises(FrozenError) { sample[:phases_ns].clear }
    assert_empty profile.finish(126)[:requests]
  end

  def test_old_or_interrupted_workers_do_not_report_fictitious_execution_times
    trace = profile
    trace.worker_exit
    sample = trace.finish(0)
    refute sample[:complete]
    assert sample[:phases_ns].key?(:unattributed)
    refute sample[:phases_ns].key?(:execute)
    early = profile.finish(126)
    refute early[:complete]
    assert_equal early[:finished_ns] - early[:connected_ns], early[:phases_ns].values.sum
  end

  def test_checkpoint_order
    trace = profile
    assert_raises(KwWasi::ProtocolError) { trace.checkpoint("??") }
    assert_raises(KwWasi::ProtocolError) { trace.checkpoint("PR") }
    trace.checkpoint("PB")
    assert_raises(KwWasi::ProtocolError) { trace.checkpoint("PB") }
  end

  def test_requires_the_service
    assert_nil Session.new.wasi_last_profile
    assert_raises(ArgumentError) { Session.new(wasi_profile: true) }
  end
end
