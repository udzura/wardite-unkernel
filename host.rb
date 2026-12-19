# frozen_string_literal: true
# rbs_inline: enabled
# Diagnostic host for pithings/unkernel v0.3.0-261211-8c60aa6, one CPU.
require "wardite"

# Wardite skips custom sections when instantiating. Read just the boot inputs.
def boot_sections(path)
  buf = StringIO.new(File.binread(path))
  buf.pos = 8
  boot = {}
  until buf.eof?
    kind = buf.getbyte
    size = Wardite::Leb128Helper.fetch_uleb128(buf)
    stop = buf.pos + size
    if kind == 0
      name = Wardite::BinaryLoader.read_name(buf)
      if name == "unkernel.initrd" || name == "unkernel.cmdline"
        boot[name] = buf.read(stop - buf.pos).to_s
      end
    end
    buf.pos = stop
  end
  boot
end

class KernelHost
  def initialize(initrd, alpine, console)
    @initrd = initrd
    @offset = 0
    @disk = alpine ? File.binread("build/alpine.erofs") : "".b
    @interactive = console
    @stdin_closed = false
    @prev = @target = @fresh = @dead = 0
    @switches = @forks = @reads = @polls = @yields = 0
    @pending = @output = "".b
    @ready = false
  end

  # The VM's host call stays on this task's Fiber. When another task switches
  # back here, @prev identifies that other task, as required by __switch_to.
  def switch_to(args)
    @prev, @target = args.fetch(0).value.to_i, args.fetch(1).value.to_i
    @fresh, @dead = args.fetch(2).value.to_i, args.fetch(3).value.to_i
    @switches += 1
    Fiber.yield(0)
    @prev
  end

  # @rbs vm: Wardite::Efflorescence::VM
  # @rbs return: Fiber
  def spawn_task(vm)
    @forks += 1
    Fiber.new do
      vm.call_unboxed("ret_from_fork", [@prev, @target])
      raise "ret_from_fork returned"
    end
  end

  # @rbs vm: Wardite::Efflorescence::VM
  def run(vm)
    parked = {}
    current = Fiber.new do
      vm.call_unboxed("_start", [])
      raise "_start returned"
    end
    loop do
      current.resume
      parked[@prev] = current if @dead == 0
      saved = parked.delete(@target)
      current = @fresh != 0 ? spawn_task(vm) : (saved || raise("missing task #{@target}"))
    end
  end

  # The bundled initramfs is the only accessible file. fd 3 is /, fd 4 is initrd.
  def preopen(m, a)
    return 8 unless a[0].value == 3
    m.write_bytes(a[1].value, [0, 1].pack("V2"))
    0
  end

  def open_initrd(m, a)
    return 44 unless a[0].value == 3 && m.read_bytes(a[2].value, a[3].value) == "initrd"
    @offset = 0
    m.write_bytes(a[8].value, [4].pack("V"))
    0
  end

  def file_stat(m, a)
    return 8 unless a[0].value == 4
    m.write_bytes(a[1].value, [4, 1, @initrd.bytesize].pack("x16Cx7Q<Q<x24"))
    0
  end

  # The kernel always passes a single iovec for these calls.
  def input(m, a)
    fd, iov, n, dst = a.map { |arg| arg.value.to_i }
    raise "unexpected readv" unless n == 1
    size = m.read_u32(iov + 4)
    if fd == 4
      bytes = @initrd.byteslice(@offset, size).to_s
      @offset += bytes.bytesize
    elsif fd == 0
      return 6 if @pending.empty?
      bytes = @pending.byteslice(0, size).to_s
      @pending = @pending.byteslice(bytes.bytesize, @pending.bytesize).to_s
    else
      return 8
    end
    m.write_bytes(m.read_u32(iov), bytes)
    m.write_bytes(dst, [bytes.bytesize].pack("V"))
    0
  end

  # @rbs wasi: Wardite::WasiSnapshotPreview1
  def output(store, args, wasi)
    result = wasi.fd_write(store, args)
    STDOUT.flush
    unless @ready
      m = store.memories.fetch(0)
      pos = args.fetch(1).value.to_i
      @output += m.read_bytes(m.read_u32(pos), m.read_u32(pos + 4))
      if @output.include?("\e[6n")
        @ready = true
        unless @interactive
          @pending = if @disk.empty?
            "uname -srm\necho SPINEL-PROBE-OK\npoweroff -f\n".b
          else
            "uname -srm\ncat /etc/alpine-release\nid\necho SPINEL-PROBE-OK\nsudo poweroff -f\n".b
          end
        end
      end
    end
    result
  end

  # Only the kernel's two subscription types: fd 0 and a relative monotonic clock.
  # The kernel raises the console IRQ itself when a poll reports stdin ready.
  def poll(m, args)
    inp, out, n, dst = args.map { |a| a.value.to_i }
    @polls += 1
    delay = -1
    clock = stdin = -1
    n.times do |i|
      b = inp + 48 * i
      if m.read_u8(b + 8) == 0
        delay = m.read_u32(b + 24) + m.read_u32(b + 28) * 4294967296
        clock = b
      elsif m.read_u8(b + 8) == 1
        stdin = b
      end
    end
    timeout = delay < 0 ? 0.1 : delay / 1e9
    if @pending.empty?
      if @interactive && @ready && !@stdin_closed && stdin >= 0
        if IO.select([STDIN], nil, nil, timeout)
          begin
            @pending = STDIN.readpartial(512)
          rescue EOFError
            @stdin_closed = true
            m.write_bytes(dst, [0].pack("V"))
            return 0
          end
        end
      elsif timeout > 0
        sleep(timeout)
      end
    end
    if stdin >= 0 && !@pending.empty?
      m.write_bytes(out, m.read_bytes(stdin, 8) + [0, 1, @pending.bytesize, 0].pack("vCx5Q<Q<"))
    elsif clock >= 0
      m.write_bytes(out, m.read_bytes(clock, 8) + ("\0" * 24))
    else
      m.write_bytes(dst, [0].pack("V"))
      return 0
    end
    m.write_bytes(dst, [1].pack("V"))
    0
  end

  def yield_once
    @yields += 1
    0
  end

  # kwblk exposes one synchronous, read-only drive to the Alpine guest.
  def block_info(m, a)
    return -19 if @disk.empty? || a[0].value != 0
    m.write_bytes(a[1].value, [@disk.bytesize, 1, 512].pack("Q<VV"))
    0
  end

  def block_submit(m, p)
    return -19 if @disk.empty? || m.read_u32(p) != 0
    op = m.read_u32(p + 4)
    return 0 if op == 2
    return -30 if op != 0
    return -5 if m.read_u32(p + 12) != 0 || m.read_u32(p + 20) != 0
    pos = m.read_u32(p + 8) * 512
    stop = pos + m.read_u32(p + 16)
    n = m.read_u32(p + 24)
    return -5 if stop > @disk.bytesize || n > 128
    n.times do |i|
      q = p + 32 + 16 * i
      len = m.read_u32(q + 8)
      return -5 if m.read_u32(q + 4) != 0 || m.read_u32(q + 12) != 0 || pos + len > stop
      m.write_bytes(m.read_u32(q), @disk.byteslice(pos, len).to_s)
      pos += len
    end
    return -5 if pos != stop
    @reads += 1
    0
  end

  def finish(code)
    $stderr.puts "[host] exit=#{code} switches=#{@switches} forks=#{@forks} polls=#{@polls} yields=#{@yields} block_reads=#{@reads}"
    exit(code)
  end
end

runtime = RUBY_ENGINE
unless RUBY_ENGINE == "spinel"
  require "wardite/wasi"
  abort "Use CRuby or Spinel" unless RUBY_ENGINE == "ruby"
  runtime = defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled? ? "yjit" : "cruby"
  if ENV["WARDITE_UNKERNEL_RUNTIME"] == "yjit" && runtime != "yjit"
    abort "YJIT is unavailable. Use a CRuby build with YJIT support."
  end
end

path = "build/unkernel.wasm"
boot = boot_sections(path)
host = KernelHost.new(boot.fetch("unkernel.initrd"), ARGV[0] == "alpine", ARGV[1] == "--console")
env = Wardite::HashModule.new({})
env.memories[:memory] = Wardite::Memory.new(2048, 2048)
uk = Wardite::HashModule.new({})
File.read("unkernel.names").split.each do |name|
  uk.register_function(name.to_sym, -> (_s, _a) { raise "unsupported import #{name}" })
end
uk.register_function(:wasm_switch_to, -> (_s, a) { host.switch_to(a) })
%w[fb serial shm usb input camera bt sound vsock].each do |key|
  uk.register_function("wasm_driver_#{key}_init".to_sym, -> (_s, _a) { -19 })
end
uk.register_function(:wasm_driver_net_init, -> (_s, _a) { -1 })
uk.register_function(:wasm_driver_virtio_init, -> (_s, _a) { 0 })
uk.register_function(:wasm_driver_console_size, -> (_s, _a) { 0 })
uk.register_function(:kw_host_jit_caps, -> (_s, _a) { 0 })
uk.register_function(:wasm_driver_block_info, -> (s, a) { host.block_info(s.memories.fetch(0), a) })
uk.register_function(:wasm_driver_block_submit, -> (s, a) { host.block_submit(s.memories.fetch(0), a[0].value.to_i) })
uk.register_function(:wasm_driver_block_reap, -> (_s, _a) { 0 })

wasi = Wardite::WasiSnapshotPreview1.new(argv: ["vmlinux", boot.fetch("unkernel.cmdline")])
w = Wardite::HashModule.new({})
%w[args_sizes_get args_get clock_time_get random_get].each do |key|
  w.register_function(key.to_sym, wasi.callable(key.to_sym))
end
w.register_function(:fd_prestat_get, -> (s, a) { host.preopen(s.memories.fetch(0), a) })
w.register_function(:path_open, -> (s, a) { host.open_initrd(s.memories.fetch(0), a) })
w.register_function(:fd_filestat_get, -> (s, a) { host.file_stat(s.memories.fetch(0), a) })
w.register_function(:fd_close, -> (_s, a) { a[0].value == 4 ? 0 : 8 })
w.register_function(:sched_yield, -> (_s, _a) { host.yield_once })
w.register_function(:poll_oneoff, -> (s, a) { host.poll(s.memories.fetch(0), a) })
w.register_function(:fd_read, -> (s, a) { host.input(s.memories.fetch(0), a) })
w.register_function(:fd_write, -> (s, a) { host.output(s, a, wasi) })
w.register_function(:proc_exit, -> (_s, a) { host.finish(a.fetch(0).value.to_i) })

ins = File.open(path, "rb") do |file|
  Wardite::BinaryLoader.load_from_buffer(file, enable_wasi: false,
    import_object: {env: env, unkernel: uk, wasi_snapshot_preview1: w})
end
$stderr.puts "[host] #{runtime} Wardite #{Wardite::VERSION}, kw_abi_version=#{ins.runtime.call_unboxed("kw_abi_version", [])}"
host.run(ins.runtime)
