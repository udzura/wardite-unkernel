# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel"
require_relative "../../lib/wardite/unkernel/network_relay"

class NetworkRelayTest < Minitest::Test
  include Wardite::Unkernel

  def relay(saved = {}, allow: [], via: :vsock, **options)
    NetworkRelay.new(saved, allow: allow, via: via, agent: __FILE__, **options)
  end

  def test_preserve_retired_addresses_and_never_recycle
    old = relay(allow: [["b.test", 80], ["a.test", 443], ["b.test", 443]])
    assert_equal :drop, old.backend
    assert_equal({"a.test" => "10.0.2.32", "b.test" => "10.0.2.33"}, old.addresses)
    current = relay(old.addresses, via: :slirp, allow: [["b.test", 9000], ["c.test", 80]])
    assert_equal :restricted, current.backend
    assert_equal "10.0.2.33", current.addresses["b.test"]
    assert_equal "10.0.2.34", current.addresses["c.test"]
    refute old.addresses.key?("c.test")
    assert_raises(ArgumentError) { relay(allow: 224.times.map { |i| ["h#{i}.test", 80] }) }
    assert_raises(ArgumentError) { relay(allow: 257.times.map { |i| ["h.test", 1000 + i] }) }
  end

  def test_invalid_tables_policies_and_mixed_backends
    [nil, {"a.test" => "10.0.2.15"}, {"*" => "10.0.2.32"},
     {"a.test" => "10.0.2.33", "b.test" => "10.0.2.33"}].each do |saved|
      assert_raises(ArgumentError) { relay(saved) }
    end
    [nil, [1], [["*.test", 80]], [["x.test", 0]], [["x.test", "80"]]].each do |allow|
      assert_raises(ArgumentError) { relay(allow: allow) }
    end
    options = {agent: __FILE__, via: :vsock, allow: []}
    [ {net: false}, {net_backend: :drop}, {forwards: {8080 => 80}},
      {guest_forwards: {["10.0.2.100", 80] => "/tmp/other"}} ].each do |invalid|
      assert_raises(ArgumentError) do
        Session.new(net: true, commands: true, network_relay: options, **invalid)
      end
    end
  end

  def test_reject_mixed_and_special_ip_results
    assert_equal "1.1.1.1", TCPProxy.public_address(["1.1.1.1"])
    assert_raises(IOError) { TCPProxy.public_address([]) }
    %w[0.0.0.0 10.0.2.2 100.64.0.2 127.0.0.1 169.254.169.254 172.16.0.1
       192.168.0.1 192.0.2.1 198.18.0.1 224.0.0.1 255.255.255.255 ::1 ::ffff:127.0.0.1].each do |ip|
      assert_raises(IOError) { TCPProxy.public_address(["1.1.1.1", ip]) }
    end
  end

  # Exercise the host check even when the guest bypasses the DNS stub
  # and the guest-side TCP listeners entirely.
  def test_direct_vsock_clients_must_match_ip_and_port
    attempts = Queue.new
    outgoing = Queue.new
    mux = Vsock.new(3, 4096) { |packet| outgoing << packet.unpack(Vsock::HEADER)[6] }
    network = relay(allow: [["api.test", 443]], connect: ->(host, port) {
      attempts << [host, port]
      raise IOError, "fixture refused"
    })
    network.attach(mux)
    [[32, 80], [33, 443], [32, 443]].each do |last, port|
      receive(mux, Vsock::REQUEST)
      assert_equal Vsock::RESPONSE, outgoing.pop(timeout: 2)
      receive(mux, Vsock::DATA, [10, 0, 2, last, port].pack("C4n"))
      assert_equal Vsock::SHUTDOWN, outgoing.pop(timeout: 2)
      receive(mux, Vsock::RESET)
    end
    assert_equal ["api.test", 443], attempts.pop(true)
    assert attempts.empty?
  ensure
    mux&.close
    network&.close
  end

  def receive(mux, op, bytes = "".b)
    header = [3, 2, 6000, NetworkRelay::TCP_PORT, bytes.bytesize, 1, op, 0, 4096, 0]
    mux.receive(header.pack(Vsock::HEADER) + bytes)
  end
end
