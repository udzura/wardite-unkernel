# frozen_string_literal: true

require_relative "helper"

module Wardite
  module Unkernel
    class Display
      ACTIVE_INTERVAL = 1.0 / 60
      attr_reader :mask, :mode, :pixels

      def initialize(pointer: :auto, &deliver)
        @deliver = deliver
        @pointer = pointer
        @mask = @targets = 0
        @down = {}
        @lock = Mutex.new
        @changed = ConditionVariable.new
        @waiting = false
        @last_request = @active_until = 0.0
        @next_motion = 0.0
        @motion = nil
        @ready = Queue.new
        @viewer = open_viewer
        unless @ready.pop(timeout: 10)
          @viewer.close
          raise IOError, "SDL display did not start"
        end
        @refresh = Thread.new { refresh }
      end

      def attach(body)
        @lock.synchronize do
          @motion = nil
          @next_motion = 0.0
          @mode = body.empty? ? nil : body.unpack("V4")
          @pixels = nil
          @changed.signal
        end
      end

      def show(data, delta: false)
        mode = @lock.synchronize do
          @waiting = false
          @changed.signal
          @mode
        end
        return unless mode
        if delta
          raise IOError, "missing framebuffer" unless @pixels
          return if data.empty?
          apply_rows(mode, data)
          return
        end
        return unless data.bytesize == mode[1] * mode[2]
        @pixels = data.freeze
        @viewer.write_image(mode, data)
      rescue Errno::EPIPE, Errno::ECONNRESET
        @lock.synchronize { @mode = nil }
      end

      def close
        @refresh.kill.join
        @viewer.close
      end

      def mask=(mask)
        @lock.synchronize do
          @mask = mask
          # Xorg can open both kwinput devices for a single pointer.
          # Keep the raw reader mask available to API users.
          @targets = case @pointer
                     when :relative then mask & 3
                     when :absolute then mask & 5
                     when :both then mask
                     else mask & 4 == 0 ? mask : mask & 5
                     end
          if (@targets & 4).zero?
            @motion = nil
            @next_motion = 0.0
          end
          release(@targets)
        end
      end

      # Linux evdev key code, e.g. 30 for A. Return false when no reader
      # has the keyboard open, or when the state didn't change.
      def key(code, down)
        @lock.synchronize do
          flush_motion
          button(0, code, down)
        end
      end

      private

      def apply_rows(mode, data)
        height, stride = mode.values_at(1, 2)
        frame = @pixels.dup
        pos = next_row = 0
        updates = []
        while pos < data.bytesize
          row, count = data.unpack("V2", offset: pos)
          pos += 8
          unless count && count > 0 && row >= next_row && row + count <= height &&
                 pos + count * stride <= data.bytesize
            raise IOError, "invalid framebuffer rows"
          end
          length = stride * count
          bytes = data.byteslice(pos, length)
          frame[row * stride, length] = bytes
          updates << [row, count, bytes]
          pos += length
          next_row = row + count
        end
        @pixels = frame.freeze
        updates.each_with_index do |(row, count, bytes), i|
          @viewer.write_image(mode, bytes, row, count, i == updates.size - 1)
        end
      end

      def open_viewer
        Helper.new("kwdisplay", "sdl2") { |event| input(event) }
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # Motion has its own deadline. Even a blocked frame must not hold
      # back the final position, or a click that depends on that position.
      def flush_motion
        return unless @motion
        emit(2, @motion)
        @motion = nil
        @next_motion = now + ACTIVE_INTERVAL
      end

      # Start the next interval when requesting a frame. A slow reply can
      # be followed immediately by a new request without queuing duplicates.
      def refresh
        @lock.synchronize do
          loop do
            time = now
            flush_motion if @motion && time >= @next_motion
            delay = @motion && @next_motion - time
            if @mode && !@waiting
              interval = time < @active_until ? ACTIVE_INTERVAL : 1.0 / 30
              frame_delay = @last_request + interval - time
              if frame_delay <= 0
                @waiting = true
                @last_request = time
                @deliver.call("P", "".b)
                next
              end
              delay = frame_delay if !delay || frame_delay < delay
            end
            @changed.wait(@lock, delay)
          end
        end
      end

      def release(keep)
        @down.keys.each do |dev, code|
          button(dev, code, false) if (keep & (1 << dev)).zero?
        end
      end

      def button(dev, code, down)
        pair = [dev, code]
        return false if @down.key?(pair) == down
        if down
          return false if (@targets & (1 << dev)).zero?
          @down[pair] = true
        else
          @down.delete(pair)
        end
        emit(dev, [[1, code, down ? 1 : 0]])
        true
      end

      def emit(dev, events)
        bytes = +"".b
        (events + [[0, 0, 0]]).each do |type, code, value|
          bytes << [dev, type, code, 0, value].pack("v4l<")
        end
        @deliver.call("K", bytes)
        @active_until = now + 0.25
        @changed.signal
      end

      def input(event)
        kind, a, b, dx, dy = event.unpack("Cl<4")
        @lock.synchronize do
          flush_motion unless kind == 3
          case kind
          when 0 then @ready << true
          when 1 then button(0, a, b != 0)
          when 2
            button(1, a, b != 0)
            button(2, a, b != 0)
          when 3
            emit(1, [[2, 0, dx], [2, 1, dy]]) if (@targets & 2) != 0
            if (@targets & 4) != 0
              @motion = [[3, 0, a], [3, 1, b]]
              if @pointer == :both || now >= @next_motion
                flush_motion
              else
                @changed.signal
              end
            end
          when 4
            [1, 2].each { |dev| emit(dev, [[2, 8, a]]) if (@targets & (1 << dev)) != 0 }
          when 5 then release(0)
          end
        end
      end
    end
  end
end
