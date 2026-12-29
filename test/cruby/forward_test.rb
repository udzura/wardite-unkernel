# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/wardite/unkernel"

class ForwardTest < Minitest::Test
  def test_forwarding_requires_valid_ports_and_network
    session = Wardite::Unkernel::Session
    assert_raises(ArgumentError) { session.new(forwards: {8080 => 80}) }
    [nil, [[8080, 80]], {0 => 80}, {8080 => 65_536}, {"8080" => 80}, {8080 => -1}].each do |mappings|
      assert_raises(ArgumentError) { session.new(net: true, forwards: mappings) }
    end
    assert session.new(net: true, forwards: {8080 => 80, 8443 => 443})
  end

  def test_only_restricted_slirp_accepts_guest_forwards
    session = Wardite::Unkernel::Session
    routes = {["10.0.2.100", 443] => "/tmp/proxy"}
    assert session.new(net: true, net_backend: :restricted, guest_forwards: routes, forwards: {8080 => 80})
    [:restricted, :drop].each do |backend|
      [false, :loopback].each do |mode|
        assert_raises(ArgumentError) { session.new(net: mode, net_backend: backend) }
      end
    end
    assert_raises(ArgumentError) { session.new(net: :restricted) }
    assert_raises(ArgumentError) { session.new(net: true, net_backend: :unknown) }
    assert_raises(ArgumentError) { session.new(net: true, net_backend: :drop, forwards: {8080 => 80}) }
    [:drop, :slirp].each do |backend|
      assert_raises(ArgumentError) { session.new(net: true, net_backend: backend, guest_forwards: routes) }
    end
    [nil, [], {"a" => "/proxy"}, {["a", 0] => "/proxy"}, {["a", "443"] => "/proxy"},
     {["a", 443, 80] => "/proxy"}, {["a", 443] => "relative"}, {["a", 443] => "/proxy\0"}].each do |invalid|
      assert_raises(ArgumentError) { session.new(net: true, net_backend: :restricted, guest_forwards: invalid) }
    end
  end

  def test_drop_keeps_the_device_without_starting_a_helper
    host = <<~'RUBY'
      abort "missing NIC" unless ENV.fetch("WARDITE_UNKERNEL_DEVICES").split(",").include?("net")
      IO.for_fd(4, "w").write(["N", 14].pack("aV"), "\0" * 12, "\x08\x06")
    RUBY
    session = Wardite::Unkernel::Session.new(net: true, net_backend: :drop, kwnet_path: "/missing",
                                           host_command: [RbConfig.ruby, "-e", host])
    assert_equal 0, session.run
  end
end
