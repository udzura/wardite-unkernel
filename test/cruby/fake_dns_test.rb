# frozen_string_literal: true

require "minitest/autorun"
require "resolv"
require_relative "../../lib/wardite/unkernel/fake_dns"

class FakeDNSTest < Minitest::Test
  Message = Resolv::DNS::Message
  IN = Resolv::DNS::Resource::IN

  def setup
    @dns = Wardite::Unkernel::FakeDNS.new("api.test" => "10.0.2.32")
  end

  def frame(bytes)
    [bytes.bytesize].pack("n") + bytes
  end

  def query(name = "api.test", type = IN::A)
    msg = Message.new(987)
    msg.rd = 1
    msg.add_question(name, type)
    msg.encode
  end

  def answer(packet)
    response = @dns.feed(frame(packet))
    assert_equal response.bytesize - 2, response.unpack1("n")
    Message.decode(response.byteslice(2..))
  end

  def test_fragmented_and_pipelined_questions
    request = frame(query("API.test"))
    response = +"".b
    (request * 2).bytes.each_slice(3) { |part| response << @dns.feed(part.pack("C*")) }
    2.times do
      n = response.slice!(0, 2).unpack1("n")
      reply = Message.decode(response.slice!(0, n))
      assert_equal [987, 1, 1, 1, 0], [reply.id, reply.qr, reply.aa, reply.rd, reply.rcode]
      name, ttl, record = reply.answer.fetch(0)
      assert_equal ["API.test", 0, "10.0.2.32"], [name.to_s, ttl, record.address.to_s]
    end
    assert_empty response
  end

  def test_unknown_name_and_absent_record_type
    assert_equal 3, answer(query("elsewhere.test")).rcode
    reply = answer(query("api.test", IN::AAAA))
    assert_equal 0, reply.rcode
    assert_empty reply.answer
  end

  def test_edns_and_invalid_questions
    packet = query.dup
    packet[10, 2] = [1].pack("n")
    packet << [0, 41, 1232, 0, 0].pack("CnnNn")
    reply = @dns.feed(frame(packet))
    assert_equal 1, reply.unpack1("@8n")
    assert_equal 1, reply.unpack1("@12n")
    assert_equal 1, answer(packet.byteslice(0...-1)).rcode
    assert_equal 1, answer(query.byteslice(0, 12) + "\xc0\x0c".b).rcode
    assert_equal 1, answer(query.byteslice(0, 13)).rcode
    assert_equal 1, answer(query.byteslice(0, 12) + "\x08api.test\0\0\1\0\1").rcode
    assert_empty @dns.feed([4097].pack("n"))
  end
end
