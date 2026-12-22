# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"

class HelperTest < Minitest::Test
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
