# frozen_string_literal: true

require "socket"
require_relative "fake_dns"
require_relative "tcp_proxy"

module Wardite
  module Unkernel
    # One host-owned route per approved (name, port). Store only the name
    # allocation in the snapshot. A cached IP must never acquire a new owner.
    class NetworkRelay
      TCP_PORT = 1054
      POOL = (32..254).map { |n| "10.0.2.#{n}" }.freeze
      attr_reader :addresses

      def initialize(saved, agent:, via:, allow:, connect: nil)
        raise ArgumentError, "expected :vsock or :slirp" unless [:vsock, :slirp].include?(via)
        raise ArgumentError, "expected a list of allowed endpoints" unless allow.is_a?(Array)
        raise ArgumentError, "expected a host connector" unless connect.nil? || connect.respond_to?(:call)
        @proxy = TCPProxy.new(connect)
        raise ArgumentError, "missing network agent" unless agent.is_a?(String) && File.file?(agent)
        @via = via
        @agent = File.binread(agent)
        raise ArgumentError, "empty network agent" if @agent.empty?
        unless saved.is_a?(Hash) && saved.values.uniq.size == saved.size &&
               saved.all? { |name, ip| hostname?(name) && POOL.include?(ip) }
          raise ArgumentError, "invalid saved network address table"
        end
        @addresses = saved.dup
        @workers = []
        @lock = Mutex.new
        @names = {}
        @targets = {}
        allow.each do |endpoint|
          unless endpoint.is_a?(Array) && endpoint.size == 2 && hostname?(endpoint[0]) && Kwnet.port?(endpoint[1])
            raise ArgumentError, "expected a lowercase hostname and TCP port"
          end
          @names[endpoint[0]] = nil
        end
        free = POOL - @addresses.values
        @names.keys.sort.each do |name|
          @names[name] = @addresses[name] ||= free.shift || raise(ArgumentError, "virtual IP pool exhausted")
        end
        allow.each do |name, port|
          @targets[[@names.fetch(name), port]] = [name.dup.freeze, port].freeze
        end
        @addresses.freeze
        @aliases = via == :vsock ? @names.values : []
        raise ArgumentError, "too many vsock TCP listeners" if via == :vsock && @targets.size > 256
      end

      def backend = @via == :vsock ? :drop : :restricted
      def bind_proxies = @via == :slirp ? @proxy.listen(@targets) : {}

      def close
        stop_workers
        @proxy.close
      end

      def attach(vsock)
        @vsock = vsock
        vsock.listen(FakeDNS::PORT, pending_limit: Vsock::WINDOW) { FakeDNS.new(@names) }
        return unless @via == :vsock
        vsock.listen_pipe(TCP_PORT) do |pipe|
          @workers.reject! { |worker| !worker.alive? }
          next false if @workers.size >= 24
          @workers << Thread.new { proxy(pipe) }
        end
      end

      def stop_workers
        @workers.each(&:kill)
        @workers.each(&:join)
        @workers.clear
      end
      private :stop_workers

      def start(vm)
        # Use a fresh verified binary, never a path inherited from guest RAM.
        result = root(vm, "sh", "-ec", UPLOAD, stdin: @agent)
        dir, newline, copy = result.partition("\n")
        unless %r{\A/tmp/kwrelay\.[a-zA-Z0-9]{8}\z}.match?(dir) && newline == "\n" && copy == @agent
          raise IOError, "network relay readback mismatch"
        end
        args = @via == :vsock ? @targets.keys.flatten.map(&:to_s) : []
        root(vm, "sh", "-ec", START, "network", dir, @aliases.join(" "), *args)
        @dir = dir
      end

      def snapshot(vm, resume)
        raise IOError, "network snapshot already pending" unless @lock.try_lock
        begin
          raise IOError, "network relay stopped" unless @dir
          root(vm, "#{@dir}/agent", "network-stop", "#{@dir}/control")
          dir, @dir = @dir, nil
          begin
            @vsock.unlisten(FakeDNS::PORT)
            @vsock.unlisten(TCP_PORT) if @via == :vsock
            stop_workers
            @proxy.pause
            root(vm, "sh", "-ec", CLEAN, "network", dir, *@aliases)
            yield
          ensure
            if resume && vm.alive?
              # kwnet still has the original guestfwd paths. Reopen the
              # same private sockets before handing the source back.
              bind_proxies
              attach(@vsock)
              start(vm)
            end
          end
        ensure
          @lock.unlock
        end
      end

      private

      def hostname?(name)
        name.is_a?(String) && name.bytesize.between?(1, 253) &&
          name.split(".", -1).all? { |part| /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/.match?(part) }
      end

      def root(vm, *args, stdin: "")
        result = vm.exec(*args, stdin: stdin, user: "0", timeout: 30)
        raise IOError, "network relay failed: #{result.stderr}" unless result.success?
        result.stdout
      end

      UPLOAD = <<~'SH'
        umask 077
        dir=$(mktemp -d /tmp/kwrelay.XXXXXXXX)
        cat > "$dir/agent"
        printf '%s\n' "$dir"
        cat "$dir/agent"
      SH

      START = <<~'SH'
        dir=$1
        ips=$2
        shift 2
        /usr/lib/kw/net wait 2>/dev/null || :
        ip link set eth0 up
        if ! ip -4 addr show dev eth0 | grep -q 'inet 10\.0\.2\.15/24 '; then
          ip addr add 10.0.2.15/24 dev eth0
        fi
        for ip in $ips; do
          ip -4 addr show dev lo | grep -Fq "inet $ip/32 " || ip addr add "$ip/32" dev lo
        done
        printf 'nameserver 127.0.0.53\n' > "$dir/resolv.conf"
        mv -f "$dir/resolv.conf" /etc/resolv.conf
        chmod 700 "$dir/agent"
        exec "$dir/agent" network "$dir/control" "$@"
      SH

      CLEAN = <<~'SH'
        dir=$1
        shift
        for ip do
          if ip -4 addr show dev lo | grep -Fq "inet $ip/32 "; then ip addr del "$ip/32" dev lo; fi
        done
        ip neigh flush dev eth0
        rm -f "$dir/agent"
        rmdir "$dir"
      SH

      def proxy(pipe)
        header = +"".b
        header << pipe.readpartial(6 - header.bytesize) while header.bytesize < 6
        # Even a direct vsock connection can only select an allowed tuple.
        ip = header.byteslice(0, 4).bytes.join(".")
        endpoint = @targets[[ip, header.unpack1("@4n")]]
        return pipe.close_write unless endpoint
        @proxy.forward(pipe, endpoint)
      rescue EOFError
        # Disconnected before sending a complete destination.
      end
    end
  end
end
