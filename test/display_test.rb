# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/wardite/unkernel"
require_relative "../lib/wardite/unkernel/display"

class DisplayTest < Minitest::Test
  class Screen < Wardite::Unkernel::Display
    attr_accessor :time

    def now
      time || super
    end

    def open_viewer
      @ready << true
      File.open(File::NULL, "w")
    end

    def event(*values)
      input(values.pack("Cl<4"))
    end
  end

  def start(pointer = :auto)
    @events = Queue.new
    @screen = Screen.new(pointer: pointer) do |tag, bytes|
      @events << bytes.unpack("v4l<" * (bytes.bytesize / 12)).each_slice(5).to_a if tag == "K"
    end
    @screen.mask = 7
    @screen
  end

  def teardown
    @screen&.close
  end

  def packet
    @events.pop(timeout: 1) || flunk("no input")
  end

  def test_xorg_has_one_pointer
    start
    @screen.event(3, 234, 567, -4, 8)
    @screen.event(2, 272, 1, 0, 0)
    @screen.event(4, -1, 0, 0, 0)
    @screen.event(5, 0, 0, 0, 0)
    assert_equal 7, @screen.mask
    assert_equal [[2, 3, 0, 0, 234], [2, 3, 1, 0, 567], [2, 0, 0, 0, 0]], packet
    assert_equal [2, 1, 272, 0, 1], packet.first
    assert_equal [2, 2, 8, 0, -1], packet.first
    assert_equal [2, 1, 272, 0, 0], packet.first
    assert_empty @events
  end

  def test_switch_releases_button_without_losing_keyboard
    start
    @screen.mask = 3
    @screen.key(30, true)
    @screen.event(2, 272, 1, 0, 0)
    @screen.mask = 7
    @screen.event(2, 272, 0, 0, 0)
    @screen.key(30, false)
    assert_equal [[0, 30, 1], [1, 272, 1], [1, 272, 0], [0, 30, 0]],
      4.times.map { packet.first.values_at(0, 2, 4) }
    assert_empty @events
  end

  def test_explicit_relative
    start(:relative).event(3, 234, 567, -4, 8)
    assert_equal [1, 2, 0, 0, -4], packet.first
    assert_empty @events
  end

  def test_both
    start(:both).event(3, 234, 567, -4, 8)
    assert_equal [1, 2], 2.times.map { packet.first.first }
  end

  def test_absolute_never_falls_back
    start(:absolute).mask = 3
    @screen.event(2, 272, 1, 0, 0)
    assert_empty @events
  end

  def test_invalid_mode
    assert_raises(ArgumentError) { Wardite::Unkernel::Session.new(display: true, pointer: :invalid) }
  end

  def test_latest_motion_precedes_button_and_key
    start.time = 1.0
    [100, 200, 300].each { |x| @screen.event(3, x, 500, 0, 0) }
    assert_equal 100, packet.first.last
    assert_empty @events
    @screen.event(2, 272, 1, 0, 0)
    assert_equal 300, packet.first.last
    assert_equal 272, packet.first[2]
    @screen.event(3, 400, 500, 0, 0)
    @screen.key(30, true)
    assert_equal 400, packet.first.last
    assert_equal 30, packet.first[2]
  end

  def test_last_motion_is_sent_while_frame_is_outstanding
    start.time = 1.0
    @screen.attach([2, 2, 8, 0x34325258].pack("V4"))
    @screen.event(3, 100, 200, 0, 0)
    @screen.event(3, 300, 400, 0, 0)
    assert_equal 100, packet.first.last
    assert_empty @events
    @screen.time = 1.02
    assert_equal 300, packet.first.last
  end

  def test_pending_motion_is_discarded_when_tablet_closes
    start.time = 1.0
    @screen.event(3, 100, 200, 0, 0)
    @screen.event(3, 300, 400, 0, 0)
    @screen.mask = 3
    @screen.event(3, 100, 200, 4, 0)
    @screen.event(3, 100, 200, 7, 0)
    @screen.key(30, true)
    assert_equal [100, 4, 7, 1], 4.times.map { packet.first.last }
    assert_empty @events
  end
end
