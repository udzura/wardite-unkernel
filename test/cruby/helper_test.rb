# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require_relative "../../lib/wardite/unkernel"

class HelperTest < Minitest::Test
  def test_explicit_helper_preserves_arguments_and_skips_compilation
    Dir.mktmpdir do |dir|
      path = File.join(dir, "prebuilt kwnet")
      File.write(path, "#!/bin/sh\ntest \"$1\" = '--loopback'\n")
      File.chmod(0o755, path)
      session = Wardite::Unkernel::Session.new(
        net: :loopback, kwnet_path: path, host_command: [RbConfig.ruby, "-e", "exit 0"]
      )
      assert_equal 0, session.run

      File.chmod(0o644, path)
      [path, dir, "#{path}.missing"].each do |invalid|
        error = assert_raises(ArgumentError) do
          Wardite::Unkernel::Session.new(net: true, kwnet_path: invalid, host_command: ["unused"]).run
        end
        assert_includes error.message, invalid
      end
    end
  end

  def test_restricted_mode_requires_acknowledgement_before_spawning_the_vm
    Dir.mktmpdir do |dir|
      path = File.join(dir, "kwnet")
      marker = File.join(dir, "booted")
      host = [RbConfig.ruby, "-e", 'File.write(ARGV.first, "started")', marker]
      ["", "\0", "\0\0", "\0\0NO", "\0\0R1"].each do |reply|
        File.write(path, "#!#{RbConfig.ruby}\nIO.for_fd(0, \"w\").syswrite(#{reply.dump})\n")
        File.chmod(0o755, path)
        vm = Wardite::Unkernel::Session.new(net: true, net_backend: :restricted,
                                            kwnet_path: path, host_command: host)
        if reply == "\0\0R1"
          assert_equal 0, vm.run
          assert File.exist?(marker)
        else
          assert_raises(IOError) { vm.run }
          refute File.exist?(marker)
        end
      end
    end
  end

  def test_prebuilt_helper_without_sources_or_arguments
    Dir.mktmpdir do |dir|
      root = File.join(dir, "read only install")
      lib = File.join(root, "lib/wardite/unkernel")
      FileUtils.mkdir_p([lib, File.join(root, "build")])
      FileUtils.cp(File.expand_path("../../lib/wardite/unkernel/helper.rb", __dir__), lib)
      path = File.join(root, "build/device")
      File.write(path, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, path)
      script = 'Wardite::Unkernel::Helper.new("device", "none").close'
      out, status = Open3.capture2e(RbConfig.ruby, "-r#{lib}/helper", "-e", script)
      assert status.success?, out
    end
  end
end
