# frozen_string_literal: true

module Wardite
  module Unkernel
    # Only called with the controller's own child, blocked at a checkpoint.
    # No PID discovery or polling thread on the short-lived execution path.
    module WasiWorkerMemory
      def self.sample(pid)
        if RUBY_PLATFORM.include?("darwin")
          darwin(pid)
        elsif RUBY_PLATFORM.include?("linux")
          linux(File.read("/proc/#{pid}/status"))
        end
      rescue LoadError, SystemCallError, IOError
        nil
      end

      def self.linux(status)
        rss = status[/^VmRSS:\s+(\d+) kB$/, 1]
        peak = status[/^VmHWM:\s+(\d+) kB$/, 1]
        return unless rss && peak

        {rss_bytes: rss.to_i * 1024, peak_rss_bytes: peak.to_i * 1024}
      end

      if RUBY_PLATFORM.include?("darwin")
        begin
          require "fiddle/import"
          extend Fiddle::Importer
          dlload "/usr/lib/libproc.dylib"
          extern "int proc_pid_rusage(int, int, void*)"
        rescue LoadError
          # A minimal Ruby build may not have Fiddle.
        rescue Fiddle::DLError
          # Sampling is optional if libproc is unavailable.
        end
      end

      def self.darwin(pid)
        return unless respond_to?(:proc_pid_rusage)

        # Darwin sys/resource.h, rusage_info_v4: uuid + 35 uint64_t fields.
        # Resident size, physical footprint and lifetime peak footprint.
        info = "\0".b * (16 + 35 * 8)
        return unless proc_pid_rusage(pid, 4, info).zero?

        rss, footprint, peak = info.unpack("@64Q2@240Q")
        {rss_bytes: rss, footprint_bytes: footprint, peak_footprint_bytes: peak}
      end
    end
  end
end
