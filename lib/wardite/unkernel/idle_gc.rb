# frozen_string_literal: true
# rbs_inline: enabled

module Wardite
  module Unkernel
    # Per-host state. Only positive kernel waits can start an idle period.
    class IdleGC
      QUIET_NS = 500_000_000
      BUSY_GAP_NS = 50_000_000
      MIN_WAIT_NS = 45_000_000
      COOLDOWN_NS = 5_000_000_000

      # @rbs state: MachineState
      # @rbs verbose: bool
      def initialize(state, verbose)
        @state = state
        @verbose = verbose
        @full_runs = 0
        @not_before = 0
        activity
      end

      def activity
        @since = -1
        @deadline = 0
        @collected = false
      end

      def full_runs
        if RUBY_ENGINE == "spinel"
          GC.stat["full_runs"].to_i
        else
          GC.stat(:major_gc_count)
        end
      end

      # Timer ticks alone don't rearm GC. Time spent running a busy guest
      # between polls must not count as time spent waiting.
      # @rbs timeout: Float
      # @rbs readers: Array[IO]
      def before_wait(timeout, readers)
        now = @state.monotonic
        activity if now - @deadline >= BUSY_GAP_NS
        @since = now if @since < 0
        budget = (timeout * 1e9).to_i
        @deadline = now + budget
        return timeout if @collected || budget < MIN_WAIT_NS || now - @since < QUIET_NS || now < @not_before

        # Spinel reports a count, not a timestamp. Start the cooldown when
        # we observe a full collection, including one during guest startup.
        runs = full_runs
        if runs != @full_runs
          @full_runs = runs
          @not_before = now + COOLDOWN_NS
        elsif readers.empty? || !IO.select(readers, nil, nil, 0.0)
          start = @state.monotonic
          collect(start) if @deadline - start >= MIN_WAIT_NS
        end
        remaining = @deadline - @state.monotonic
        remaining > 0 ? remaining / 1e9 : 0.0
      end

      def collect(start)
        GC.start
        finish = @state.monotonic
        @full_runs = full_runs
        @not_before = finish + COOLDOWN_NS
        @collected = true
        $stderr.puts "[host] idle_gc start_ns=#{start} elapsed_ns=#{finish - start}" if @verbose
      end
    end
  end
end
