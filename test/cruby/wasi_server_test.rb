# frozen_string_literal: true

require "minitest/autorun"
require "rbconfig"
require_relative "../../lib/wardite/unkernel/wasi_server"

class WasiServerTest < Minitest::Test
  include Wardite::Unkernel

  def test_initial_allocations
    wasm = "\0asm\1\0\0\0".b
    WasiLimits.check(wasm + "\x05\x03\x01\0\x01")
    [
      "\x05\x04\x01\0\x81\x20".b, # 4097 pages
      "\x05\x03\x01\x03\x01", # shared
      "\x08\x01\0", # start
      "\x05\x01\x01", # incomplete
      "\x05\x80\x80\x80\x80\x80\0".b
    ].each do |section|
      assert_raises(KwWasi::ProtocolError) { WasiLimits.check(wasm + section) }
    end
  end

  def test_reject_invalid_worker_statistics_before_forwarding
    ["L", "X" + "\0" * (8 * MemoryStats::RUNTIME.size)].each do |payload|
      code = <<~RUBY
        STDIN.read(16)
        STDOUT.write([0, #{payload.bytesize}].pack("V2") + #{payload.inspect})
      RUBY
      worker = WasiServer::Worker.new([RbConfig.ruby, "-e", code])
      assert_raises(KwWasi::ProtocolError) do
        worker.run(nil, "", "", 0) { flunk "unexpected sample" }
      end
    end
  end

  def test_close_kills_a_computing_worker_and_reaps_it
    code = <<~'RUBY_CODE'
      STDIN.read(16)
      STDOUT.write([18, 4, Process.pid].pack("V3"))
      STDOUT.flush
      sleep 60
    RUBY_CODE
    worker = WasiServer::Worker.new([RbConfig.ruby, "-e", code])
    ready = Queue.new
    link = Object.new
    link.define_singleton_method(:exchange) do |_op, bytes|
      ready << bytes.unpack1("V")
      [0].pack("V")
    end
    thread = Thread.new { worker.run(link, "", "", 0) }
    pid = ready.pop(timeout: 5)
    assert pid
    worker.cancel
    assert thread.join(5)
    assert_raises(Errno::ECHILD) { Process.wait(pid, Process::WNOHANG) }
  ensure
    worker&.cancel
    thread&.join(5)
  end
end
