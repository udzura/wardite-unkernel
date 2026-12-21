# frozen_string_literal: true

require "minitest/autorun"
require "pty"
require_relative "../../script/command_output"

class CommandOutputTest < Minitest::Test
  def test_terminal_returns_to_column_one_once_per_line
    [%w[opost onlcr], %w[opost -onlcr], %w[-opost onlcr]].each do |flags|
      PTY.open do |master, slave|
        assert system("stty", *flags, in: slave)
        before = IO.popen(["stty", "-g"], in: slave, &:read)
        CommandOutput.write(slave, "EV_REL 1 2\nEV_SYN 0 0\r\nend".b)
        slave.flush
        master.timeout = 2
        assert_equal before, IO.popen(["stty", "-g"], in: slave, &:read)
        assert_equal "EV_REL 1 2\r\nEV_SYN 0 0\r\nend", master.gets("end"), flags.join(" ")
      end
    end
  end

  def test_redirected_output_stays_binary
    bytes = "\xff\0\n\r\n".b
    IO.pipe do |reader, writer|
      CommandOutput.write(writer, bytes)
      writer.close
      assert_equal bytes, reader.read.b
    end
  end
end
