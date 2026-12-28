# frozen_string_literal: true

require "fileutils"
require "ipaddr"
require "socket"
require "tmpdir"

module Wardite
  module Unkernel
    # Both transports ultimately choose a pre-authorized host/port pair.
    # Resolve that host on the controller for each TCP connection. Never
    # resolve arbitrary guest questions or re-resolve after checking an IP.
    class TCPProxy
      # Exclude special-use ranges (including loopback, shared, link-local,
      # documentation, benchmarking and reserved space) and multicast.
      RESERVED = %w[
        0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
        172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.31.196.0/24
        192.52.193.0/24 192.88.99.0/24 192.168.0.0/16 192.175.48.0/24
        198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/3
      ].map { |cidr| IPAddr.new(cidr) }.freeze

      def self.connect(host, port)
        answers = Socket.getaddrinfo("#{host}.", port, Socket::AF_INET, Socket::SOCK_STREAM, 0, 0, false)
        ip = public_address(answers.map { |entry| entry.fetch(3) })
        TCPSocket.new(ip, port, connect_timeout: 10)
      end

      def self.public_address(answers)
        ips = answers.map { |ip| IPAddr.new(ip) }
        if ips.empty? || ips.any? { |ip| !ip.ipv4? || RESERVED.any? { |range| range.include?(ip) } }
          raise IOError, "refusing non-public IPv4 destination"
        end
        ips.first.to_s
      end

      def initialize(connect)
        @connect = connect || TCPProxy.method(:connect)
        @listeners = {}
        @workers = []
      end

      # libslirp opens a Unix stream without destination metadata. Give
      # each endpoint its own private listener, even for a shared IP.
      def listen(targets)
        return {} if targets.empty?
        @dir ||= Dir.mktmpdir("kw")
        routes = {}
        targets.each do |pair, endpoint|
          path = File.join(@dir, routes.size.to_s)
          @listeners[UNIXServer.new(path)] = endpoint
          routes[pair] = path
        end
        @stop, @signal = IO.pipe
        @acceptor = Thread.new do
          inputs = @listeners.keys + [@stop]
          loop do
            ready = IO.select(inputs).first
            break if ready.include?(@stop)
            ready.each do |listener|
              client = listener.accept_nonblock(exception: false)
              next if client == :wait_readable
              @workers.reject! { |worker| !worker.alive? }
              if @workers.size >= 64
                client.close
              else
                @workers << Thread.new(client, @listeners.fetch(listener)) do |io, target|
                  forward(io, target)
                ensure
                  io.close
                end
              end
            end
          end
        end
        routes
      end

      def pause
        @signal&.close
        @acceptor&.join
        @stop&.close
        @listeners.each_key do |listener|
          path = listener.path
          listener.close
          File.unlink(path)
        end
        @listeners.clear
        @workers.each(&:kill)
        @workers.each(&:join)
        @workers.clear
      end

      def close
        pause
        FileUtils.remove_entry(@dir) if @dir
      end

      def forward(client, endpoint)
        upstream = @connect.call(*endpoint)
        client.on_close { upstream.close } if client.is_a?(Vsock::Pipe)
        reader = Thread.new { copy(upstream, client) }
        copy(client, upstream)
        reader.join
      rescue IOError, SystemCallError, SocketError
        # Refused destination, disconnected peer or cancellation.
      ensure
        upstream&.close
        reader&.kill&.join
        finish(client) unless reader
      end

      private

      def copy(input, output)
        loop { output.write(input.readpartial(16_384)) }
      rescue IOError, SystemCallError
        # EOF or a peer closing during a transfer.
      ensure
        finish(output)
      end

      def finish(output)
        output.close_write
      rescue IOError, SystemCallError
        # Already reset by the peer.
      end
    end
  end
end
