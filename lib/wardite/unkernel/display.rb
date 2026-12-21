# frozen_string_literal: true

require_relative "helper"

module Wardite
  module Unkernel
    class Display
      attr_reader :mask, :mode, :pixels

      def initialize(&deliver)
        @deliver = deliver
        @mask = 0
        @down = {}
        @lock = Mutex.new
        @waiting = false
        @ready = Queue.new
        @viewer = Helper.new("kwdisplay", "sdl2") { |event| input(event) }
        unless @ready.pop(timeout: 10)
          @viewer.close
          raise IOError, "SDL display did not start"
        end
        @refresh = Thread.new do
          loop do
            sleep(1.0 / 30)
            if @mode && !@waiting
              @waiting = true
              @deliver.call("P", "".b)
            end
          end
        end
      end

      def attach(body)
        @mode = body.empty? ? nil : body.unpack("V4")
        @pixels = nil
      end

      def show(data)
        @waiting = false
        return unless @mode && data.bytesize == @mode[1] * @mode[2]
        @pixels = data.freeze
        @viewer.write_image(@mode, data)
      rescue Errno::EPIPE, Errno::ECONNRESET
        @mode = nil
      end

      def close
        @refresh.kill.join
        @viewer.close
      end

      def mask=(mask)
        @lock.synchronize do
          @mask = mask
          release(mask)
        end
      end

      # Linux evdev key code, e.g. 30 for A. Return false when no reader
      # has the keyboard open, or when the state didn't change.
      def key(code, down)
        @lock.synchronize { button(0, code, down) }
      end

      private

      def release(keep)
        @down.keys.each do |dev, code|
          button(dev, code, false) if (keep & (1 << dev)).zero?
        end
      end

      def button(dev, code, down)
        pair = [dev, code]
        return false if @down.key?(pair) == down
        if down
          return false if (@mask & (1 << dev)).zero?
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
      end

      def input(event)
        kind, a, b, dx, dy = event.unpack("Cl<4")
        @lock.synchronize do
          case kind
          when 0 then @ready << true
          when 1 then button(0, a, b != 0)
          when 2
            button(1, a, b != 0)
            button(2, a, b != 0)
          when 3
            emit(1, [[2, 0, dx], [2, 1, dy]]) if (@mask & 2) != 0
            emit(2, [[3, 0, a], [3, 1, b]]) if (@mask & 4) != 0
          when 4
            [1, 2].each { |dev| emit(dev, [[2, 8, a]]) if (@mask & (1 << dev)) != 0 }
          when 5 then release(0)
          end
        end
      end
    end
  end
end
