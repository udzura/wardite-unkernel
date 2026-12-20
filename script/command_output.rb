# frozen_string_literal: true

# kwtty pipes return the program's bytes. A terminal with output processing
# or ONLCR disabled needs an explicit CR to return to the first column.
module CommandOutput
  def self.write(io, bytes)
    if io.tty? && bytes.include?("\n")
      flags = terminal_flags(io)
      if flags.include?("-opost") || flags.include?("-onlcr")
        bytes = bytes.gsub(/(?<!\r)\n/, "\r\n")
      elsif flags.include?("opost") && flags.include?("onlcr")
        bytes = bytes.gsub("\r\n", "\n")
      end
    end
    io.write(bytes)
  end

  def self.terminal_flags(io)
    IO.popen({"LC_ALL" => "C"}, ["stty", "-a"], in: io, err: File::NULL, &:read).split(/[\s;]+/)
  rescue SystemCallError
    [] # Keep the original bytes if stty is unavailable.
  end
  private_class_method :terminal_flags
end
