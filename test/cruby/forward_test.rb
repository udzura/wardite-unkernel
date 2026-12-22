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
end
