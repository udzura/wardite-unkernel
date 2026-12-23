# frozen_string_literal: true

require "digest"
require "json"
require "tmpdir"

module Wardite
  module Unkernel
    # A private directory of trusted local VM state. Only publish the name
    # once both the memory stream and the matching disk have been written.
    class Snapshot
      attr_reader :metadata, :devices, :services

      def self.create(path, devices, metadata)
        raise Errno::EEXIST, path if File.exist?(path) || File.symlink?(path)
        tmp = Dir.mktmpdir(".snapshot-", File.dirname(path))
        manifest = {"version" => 1, "devices" => devices, "metadata" => metadata}
        memory = File.join(tmp, "memory.bin")
        disk = File.join(tmp, "disk.bin")
        File.open(memory, "wbx", 0o600) do |io|
          manifest["services"] = {}
          yield io, disk, manifest["services"]
          io.fsync
        end
        manifest["memory"] = Digest::SHA256.file(memory).hexdigest
        manifest["disk"] = Digest::SHA256.file(disk).hexdigest if devices.fetch("data")
        File.open(File.join(tmp, "manifest.json"), "wbx", 0o600) do |io|
          json = JSON.generate(manifest)
          raise IOError, "snapshot metadata too large" if json.bytesize > 1 << 20
          io.write(json)
          io.fsync
        end
        File.rename(tmp, path)
        tmp = nil
        path
      ensure
        FileUtils.remove_entry(tmp) if tmp
      end

      def initialize(path)
        @path = path
        stat = File.lstat(path)
        unless stat.directory? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
          raise IOError, "expected a private snapshot directory"
        end
        @manifest = open_file("manifest.json") do |io|
          raise IOError, "invalid snapshot manifest" if io.size > 1 << 20
          JSON.parse(io.read)
        end
        raise IOError, "unsupported snapshot version" unless @manifest.fetch("version") == 1
        @metadata = @manifest.fetch("metadata")
        @devices = @manifest.fetch("devices")
        @services = @manifest.fetch("services", {})
      end

      def verify!
        memory {}
        disk {} if @devices.fetch("data")
        self
      end

      def memory(&block) = verified("memory", &block)
      def disk(&block) = verified("disk", &block)

      private

      def open_file(name)
        flags = File::RDONLY | File::NONBLOCK | File::NOFOLLOW
        File.open(File.join(@path, name), flags) do |io|
          stat = io.stat
          unless stat.file? && stat.uid == Process.uid && stat.nlink == 1
            raise IOError, "invalid snapshot file: #{name}"
          end
          yield io
        end
      end

      def verified(key)
        open_file("#{key}.bin") do |io|
          digest = Digest::SHA256.new
          while (bytes = io.read(1 << 20))
            digest.update(bytes)
          end
          raise IOError, "snapshot #{key} checksum mismatch" unless digest.hexdigest == @manifest.fetch(key)
          io.rewind
          yield io
        end
      end
    end
  end
end
