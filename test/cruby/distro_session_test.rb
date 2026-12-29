# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel"

class DistroSessionTest < Minitest::Test
  class Session < Wardite::Unkernel::Session
    attr_reader :events

    def run
      @events = [:ready]
      @ready << true
      sleep
    end

    def exec(*args)
      @events << args
      Struct.new(:success?).new(true)
    end

    def resume_as(guest)
      devices = snapshot_devices.merge("guest" => guest)
      @restore = Struct.new(:devices).new(devices)
    end
  end

  def session(**overrides)
    options = {guest: "distro", commands: true, host_command: ["host"],
               root_check: ->(vm) { vm.events << :check; true }}
    Session.new(**options.merge(overrides))
  end

  def test_requirements
    [{host_command: nil}, {commands: false}, {root_check: nil}, {root_check: true},
     {display: true}, {guest: "other"}, {net: true}, {data: "disk"}, {share: "."},
     {wasi: true}, {guest: "alpine"}].each do |options|
      assert_raises(ArgumentError) { session(**options) }
    end
  end

  def test_saved_guest_and_restore_order
    vm = session
    assert_equal({"guest" => "distro", "data" => false, "net" => "false"}, vm.send(:snapshot_devices))
    vm.resume_as("distro")
    vm.start
    assert_equal [:ready, ["/bin/true"], :check], vm.events
  ensure
    vm&.stop
  end

  def test_cold_boot
    vm = session.start
    assert_equal [:ready, :check], vm.events
  ensure
    vm&.stop
  end

  def test_rejection_stops_worker_before_return
    vm = session(root_check: ->(_) { false })
    assert_raises(IOError) { vm.start }
    refute vm.alive?
    vm = session(root_check: ->(_) { raise "wrong root" })
    vm.resume_as("distro")
    assert_equal "wrong root", assert_raises(RuntimeError) { vm.start }.message
    refute vm.alive?
    other = session
    other.resume_as("alpine")
    assert_raises(ArgumentError) { other.start }
    assert_nil other.events
  end

  def test_legacy_restore
    %w[base alpine].each do |guest|
      vm = Session.new(guest: guest, commands: true)
      vm.resume_as(guest)
      vm.start
      assert_equal [:ready, ["/bin/true"]], vm.events
    ensure
      vm&.stop
    end
  end
end
