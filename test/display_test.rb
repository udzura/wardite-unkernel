# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/wardite/unkernel"
require_relative "../lib/wardite/unkernel/display"

class DisplayTest < Minitest::Test
  class Screen < Wardite::Unkernel::Display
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
end
