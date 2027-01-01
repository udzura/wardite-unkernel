# wardite-unkernel

Boot Linux from [unkernel](https://github.com/pithings/unkernel) on [Wardite](https://github.com/udzura/wardite), a WebAssembly runtime written in Ruby. By default, [Spinel](https://github.com/matz/spinel) compiles Wardite and the Ruby host into one native executable. The same host also runs on CRuby with or without YJIT.

The host runs the official `unkernel.wasm` unchanged. It uses Ruby fibers for Linux task switches and can boot either the bundled BusyBox shell or a read-only Alpine Linux image.

[日本語の手順と検証記録](docs/verification-ja.md) · [Alpine boot times](#alpine-boot-times) · [Host source](lib/wardite/unkernel/host.rb) · [Alpine boot log](docs/results/alpine.log)

## Use the host from a spin package

The 0.4.1 release works with Spinel `2fd3bb6c2` and Wardite `v1.5.0`.
Add this dependency to a Spinel application. The Git tag is sufficient.

```toml
[dependencies]
wardite-unkernel = { git = "https://github.com/udzura/wardite-unkernel.git", ref = "v0.4.1" }
```

For a quick example, save the following as `bin/guest.rb`. The kernel contains
the BusyBox initramfs, so this example only needs one download.

```ruby
require "wardite-unkernel"

host = Wardite::Unkernel::Host.new(console: false, input: "uname -srm\npoweroff -f\n")
status = host.boot("build/images/unkernel.wasm")
puts "guest exited with status #{status}"
exit status
```

```sh
spin vendor
. ./vendor/packages/wardite-unkernel-0.4.1/script/fetch.sh
fetch_guest build/images base
spin build guest -- -O2
./build/bin/guest
```

For an Alpine console use `fetch_guest build/images alpine` and
`Host.new(alpine_path: "build/images/alpine.erofs")`. The console reads stdin
and writes stdout. Use `sudo poweroff -f` inside Alpine to shut down. Only
load kernels, images and project files you trust.

Requiring the package does not inspect ARGV, open a disk or start a VM.
A Host handles a single boot. Optional `input:` bytes are delivered at the
first shell prompt. `boot` returns the guest exit status to the application.
Create another Host to boot again. The built-in probe and process exit are
confined to the [CLI wrapper](host.rb).

Starting with 0.4.1, pass `idle_gc: true` to `Host.new` or
`Wardite::Unkernel.boot` to allow an extra full GC in the VM process.
The default is off. A custom host should pass
`idle_gc: ENV["WARDITE_UNKERNEL_IDLE_GC"] == "1"` to `Host.new`.
After the shell is ready, the host looks for 500 ms of quiet and at least
45 ms until the next kernel timer. It skips pending I/O, waits five seconds
after observing a full collection and collects at most once per idle period.
The host deducts GC time from the wait. Input arriving during GC can still
be delayed, and Spinel's periodic full collections remain enabled.

The [session controller](lib/wardite/unkernel/session.rb) can run in a
separate Ruby process. Pass `host_command:` as an argument vector for a custom
VM executable and `console_io:` as a duplex stream for its serial terminal.
The VM reads `WARDITE_UNKERNEL_DEVICES` and `WARDITE_UNKERNEL_EXEC` as shown
in the wrapper. Device packets use descriptors 3 and 4. A session started by
`Wardite::Unkernel.boot` exposes commands over vsock and `alive?` for monitoring.

For a custom root disk, pass `guest: "distro"`, `host_command:` and a
`root_check:` callable to `Wardite::Unkernel.boot`. The callable receives
the session after transport readiness on a fresh boot or after the resume
round trip. Use `vm.exec` to inspect `/run/kw-base` and the mounted root.
Return `true` only for the expected image. Any other result or an exception
stops the VM before control reaches the boot block. The transport can also
be ready in unkernel's rescue shell.

Distro sessions currently run headless with no data disk, share, network
or WASI service. These services would otherwise become available before
the check. A snapshot records `distro` as its guest, so restoring one
requires the same profile and a fresh check. The caller is responsible
for checking the actual disk and kernel bytes before launch.

Run `spin test` for the package entry point, `./script/test-unit` for the CRuby
tests and `./script/test-embed` for two boots in one standalone application.
The existing `./run` command builds its own pinned toolchain independently.

## Two-CPU host

The optional [SMP host](lib/wardite/unkernel/smp_host.rb) on `main` boots
`unkernel-smp.wasm` with two CPUs. This needs a Wardite build with shared
memory and Wasm atomics. For Spinel, set `SPINEL_WORKERS=2` before starting
the first thread. A spin application can select the host explicitly.

```ruby
require "lib/wardite/unkernel/smp_host"

host = Wardite::Unkernel::SmpHost.new(console: false, input: "cat /sys/devices/system/cpu/online\npoweroff -f\n")
exit host.boot("build/images/unkernel-smp.wasm")
```

Each CPU runs its own Wardite instance and task scheduler on a host thread.
They share 128 MiB of linear memory. CPU 0 owns device I/O. A notification
on its interrupt word wakes the host even while it waits for device input.
Either CPU can write the login prompt or power off the guest. Use a fresh
boot with kwemu JIT off. Snapshot and resume are unsupported, and runtime
memory statistics describe CPU 0 only.

The host tests use the Wardite library directly. From this checkout, run
`ruby -I../wardite/lib -e 'Dir["test/smp/*_test.rb"].sort.each { |f| require_relative f }'`
with the path to a compatible Wardite checkout.

## Inspect VM memory

Run this from the checkout with `ruby -Ilib`. The controller asks the VM
thread for a sample over the device pipes. This works during another
guest command and does not require a guest agent or a mounted filesystem.

```ruby
require "wardite/unkernel"

Wardite::Unkernel.boot(kwemu_jit: true) do |vm|
  vm.exec("uname", "-m")
  stats = vm.memory_stats(timeout: 5)
  p stats[:kernel]
  p stats[:kwemu]
  p stats[:host]
end
```

Each call returns a fresh hash suitable for JSON serialization.

| Section | What it measures |
| --- | --- |
| `:kernel` | [Wardite runtime counters](https://github.com/udzura/wardite/blob/3917f8a9be062e6477b88c1c637b42ef725c13ef/docs/memory-stats.md) for the kernel, including guest-visible linear memory, function counts, MIR, serialized buffers and WMIR mappings. |
| `:kwemu` | `linked_memory_stats` for generated Wasm still installed in the kernel table. Each linked instance counts once, excluding the shared kernel memory. Includes `enabled`, current `active_slots` and lifetime `compiled`, `failed` and `freed` counts. |
| `:host` | Initramfs and read-only root image bytes held by the VM host. |
| `:kwwasi` | Statistics for the WASI service, or `nil` when the service is off. |

The three MIR sizes are `mir_bytecode_bytes`, `mir_instruction_bytes` and
`mir_metadata_bytes`. Native code generated by Wardite's own JIT appears
separately in `jit_code_bytes`. These are logical sizes. A WMIR record is
part of its mapping, and a mapping need not be resident. Do not sum the
report to estimate process RSS or physical footprint.

Sampling walks the runtime and table on demand. The default timeout is
five seconds. The call raises `Timeout::Error` on timeout and `IOError`
if the VM exits or an older custom host lacks this capability. Rebuild
custom hosts with the same library as the controller. Run
`./script/test-jit` to check generated code on Alpine.

## Save and resume a session

Starting with 0.4.0, you can save a running guest and resume it in a new
session. Run this Ruby example from the repository root, or run
`./script/test-snapshot` to exercise two independent restores while the
source keeps running.

```ruby
require_relative "lib/wardite/unkernel"

Wardite::Unkernel.boot(data: "working.ext4") do |vm|
  vm.exec("sh", "-c", "echo ready >/dev/shm/marker")
  vm.snapshot("ready")
end

Wardite::Unkernel.boot(restore: "ready", data: "branch.ext4") do |vm|
  puts vm.exec("cat", "/dev/shm/marker").stdout
end
```

Use a new directory name for each save and a new disk path for every
restore. Omit `data:` on both sides for a memory-only guest. Use the same
guest, kernel, root image and `net:` value. Host network backends and port
forwards can change. External connections need to reconnect. An active
kwtty command can be saved once its input has reached the guest. Only the source sends
output and exit status to the original client. Restores drain those pipes
so the command can continue and write results inside the guest.
The Linux park operation
can refuse a busy task or outstanding I/O. Retry after it settles.
For a read-only 9P share, pass the same host directory and guest target.
The controller reopens saved handles beneath that root and checks device
and inode numbers. Host files remain live, so changing their contents is
visible outside the snapshot. Display sessions cannot be saved.

The private directory holds `manifest.json`, `memory.bin` and, when
persistent, sparse extents in `disk.bin`. This local format contains RAM
and secrets. Use only trusted snapshots. SHA-256 checks catch accidental
damage. Custom VM commands must preserve fd 5 on restore in addition to
the device pipes. The host uses the kernel's `kw_resume` entry point and
checks a guest command before returning from a restore.

## Start a shell

Tested on Apple Silicon macOS. All modes use `curl`, `tar` and `shasum`. The first run needs an internet connection. Spinel also needs `make` and Clang from Xcode Command Line Tools. The initial build can take a few minutes.

```sh
git clone https://github.com/udzura/wardite-unkernel.git
cd wardite-unkernel
./run alpine --console
```

Choose a runtime with `--runtime`. Both CRuby modes use `ruby` on your PATH and unpack the pinned Wardite source locally. They skip the Spinel download and build.

| Runtime | Alpine shell | BusyBox shell |
| --- | --- | --- |
| Spinel (default) | `./run alpine --console` | `./run base --console` |
| CRuby | `./run --runtime cruby alpine --console` | `./run --runtime cruby base --console` |
| CRuby with YJIT | `./run --runtime yjit alpine --console` | `./run --runtime yjit base --console` |

We tested CRuby 4.0.9. The launcher clears `RUBYOPT`, `RUBYLIB` and the Ruby JIT enable flags for the child process. The `yjit` mode passes `--yjit` and checks that YJIT is running. If your Ruby build lacks YJIT, choose `cruby`.

At the **Alpine guest prompt**, try these commands. The last one powers off the guest.

```console
~ ⇒ uname -srm
Linux 7.3.8+ aarch64
~ ⇒ cat /etc/alpine-release
3.24.4
~ ⇒ sudo poweroff -f
```

BusyBox runs as root. Enter `poweroff -f` in that guest to quit. Closing stdin alone leaves the guest running.

## Repeat the boot checks

Omit `--console` to send the test commands automatically and shut down the guest. The default guest is Alpine.

| Command | What it does |
| --- | --- |
| `./run base` | Boot the bundled initramfs, run `uname` and an echo check, then power off. |
| `./run alpine` or `./run` | Also mount Alpine and check the release and user identity. |
| `./script/test` | Verify both guests on Spinel, including their output and exit status. |
| `./script/test cruby` or `./script/test yjit` | Run both checks on the selected Ruby runtime. |
| `./build.sh` | Rebuild the native host with two compiler jobs. See `build/compile.log` for diagnostics. |

`./run` downloads missing inputs and verifies their SHA-256 hashes. Dependencies, images, logs and the native executable stay in `build/`. No sibling checkout, system-wide gem installation or Node.js runtime is needed to boot.

## Keep guest files

```sh
./run alpine --data build/data.ext4 --console
```

The first run creates a sparse 4 GiB ext4 disk from the kernel's
`unkernel.datadisk` template. The Ruby device process opens it exclusively.
Reuse the same path next time. The Alpine image stays read-only on wda.
Linux mounts kwdata on wdb under /data and uses it for the writable overlay.
With `base`, the disk is wda and files under /data persist.
Use `sync` before a forced poweroff. Back up valuable images before use.

Only the optional devices need a separate CRuby process. It talks to the
host over inherited pipes, independently of the guest console. Run
`ruby test/cruby/disk_test.rb` and `./script/test-data` to check disk operations
and two consecutive Alpine boots. Run `--measure` without device options
to reproduce the original workload.

## Execute commands over vsock

```sh
./run alpine --exec uname -srm
./run base --exec sh -c 'echo hello; echo warning >&2; exit 7'
```

Put `--exec` last, followed by the program and its arguments. The CLI
returns the program's output and status. The guest console is separate.
The Ruby API can reuse one guest for multiple commands. Boot waits for
the bundled shell's first cursor position request before starting commands.
This avoids competing with login while kwtty drains the last bytes of
a command. The guest still limits this drain to 50 ms without progress
after exit. Command output and status come from kwtty over vsock.

```ruby
# ruby -Ilib example.rb
require "wardite/unkernel"

Wardite::Unkernel.boot(guest: "alpine") do |linux|
  p linux.exec("uname", "-srm").stdout
  result = linux.exec("cat", stdin: "hello\n")
  p [result.stdout, result.stderr, result.exitstatus, result.termsig]
end
```

Use CRuby 4.0 for the controller. `runtime: "spinel"` selects the default VM.
Pass `data:` for persistence or `log:` with a filename to capture the console.
Alpine commands run as user and the base guest runs as root. Pass `user: "0"`
to `exec` to run as guest root. Arguments are literal. Input and output are
buffered in memory. The timeout is 600 seconds by default.
The block calls `shutdown` (sync and poweroff) on exit. Without a block,
call it yourself. The transport uses AF_VSOCK streams, credit flow control
and kwtty port 1022 in pipes mode. Run `./script/test-exec` for a binary
round trip larger than one credit window.

## Run a WASI command inside Linux

Enable `--wasi` (off by default) for a **trusted** guest and commands. The
shipped Alpine image registers `/usr/lib/kw/kwwasi` with binfmt_misc.
Executable wasm32-wasi Preview 1 commands run in separate Wardite processes
on the host. File operations go back to the guest process over vsock port
1021, using its Linux credentials, working directory and descriptors.
Networking is optional. No additional runtime binary is required.
Reads, writes, file metadata and directory changes use the guest's filesystems.
`poll_oneoff` supports guest descriptors and realtime or monotonic timers.
One call handles up to 4,096 subscriptions and a timeout of 2,147,483,647 ms.

For example, build a command with Zig and make it available via a 9P share.

```sh
mkdir -p build/demo
printf '#include <stdio.h>\nint main(void) { puts("hello"); }\n' >build/demo/hello.c
zig cc -target wasm32-wasi -mcpu=generic -O2 -s build/demo/hello.c -o build/demo/hello.wasm
./run alpine --wasi --share "$PWD/build/demo" --exec sh -ec \
  'cp /mnt/host/hello.wasm /tmp/hello.wasm; chmod +x /tmp/hello.wasm; /tmp/hello.wasm'
```

The same command works from `--console`. To transfer the module without a
share, use the Ruby API.

```ruby
require "wardite/unkernel"

Wardite::Unkernel.boot(wasi: true) do |vm|
  bytes = File.binread("build/demo/hello.wasm")
  result = vm.exec("sh", "-ec", "cat >/tmp/hello.wasm && chmod 700 /tmp/hello.wasm", stdin: bytes)
  raise result.stderr unless result.success?
  puts vm.exec("/tmp/hello.wasm").stdout
end
```

The VM and worker use the selected runtime. With a custom `host_command:`,
also pass a `wasi_command:` argument vector for the dedicated worker, for
example `[File.expand_path("build/wardite-unkernel"), "--wasi-worker"]`.
The controller starts a fresh child for every invocation and reaps it when
the program returns, the guest process dies or the VM shuts down. Snapshot
restore drops active WASI connections. Start the commands again after restore.

This experimental profile accepts up to four commands per VM, 32 MiB of
Wasm per command, a 60-second upload, 256 MiB of linear memory, one table
with up to 262,144 entries and 60 CPU seconds per child. These limits do
not cap total host memory or provide a sandbox for untrusted modules.
Use an exported `_start` with no arguments or results. Start sections,
shared memories, threads, socket imports, Preview 0 and components are
unsupported. Unimplemented recognized calls return ENOSYS. Load errors
return 126, and a trap while running the command returns 134.

Run `./script/test-wasi` with Zig on PATH for the Alpine integration test.
After a Spinel build, `./script/test-wasi-worker` also tests the worker
directly using `wat2wasm` from WABT.
See [backward seeks and buffered file closes](docs/kwwasi-seek.md) for
the regression tests and the signed offset conversion.

### Cache repeated WASI commands

`--wasi-cache` enables both WASI and caching. In Ruby pass
`wasi: true, wasi_cache: true` and call `vm.wasi_cache_stats` for upload,
transfer hit and MIR hit counts and retained module bytes. Run
`./script/test-wasi --cache` to check reuse and invalidation.

For controlled comparisons, the Ruby API also accepts `wasi_cache: :transfer`
(reuse settled modules, no MIR files) or `wasi_cache: :mir` (upload every
time, cache MIR by content). The ordinary `true` and `false` settings
still switch both layers together. Each invocation uses a new worker.
Run `script/test-wasi --transfer-only` and `script/test-wasi --mir-only`
to exercise both policies.

Enable this only when you trust **all processes in the guest**. The guest
supplies file identities. A process able to speak the protocol could claim
another file's identity. Each VM starts with an empty cache. An unchanged
file can skip subsequent uploads once kwwasi reports a settled identity
(size, device, inode, mtime and ctime) at both ends of a transfer. Files
changed within the last two seconds still need an upload. Wardite also
caches MIR by content with SHA-256 verification. Each invocation gets
fresh arguments, environment, memory, file descriptors and worker state.

The controller holds at most eight distinct modules totaling up to 32 MiB.
It trims completed MIR files to 128 MiB after each worker and removes
the private temporary directory on shutdown. Snapshots exclude both caches.
Use `vm.memory_stats.dig(:kwwasi, :cache)` to inspect these separately.
It returns `nil` when caching is off. With caching enabled, `wasm_modules`
and `wasm_bytes` count distinct module strings in the controller. `mir_files`
and `mir_file_bytes` count published MIR2 files and their logical sizes on
disk. Sampling reads file metadata only. A worker can publish a new file
while the controller samples, so the report is a best-effort view.
See the [guest command timings and reproduction steps](docs/kwwasi-performance.md).

### Profile a WASI command

See the [phase measurements and worker memory comparison](docs/kwwasi-phase2.md)
for first and repeated commands with each cache mode. To run the comparison
locally after rebuilding the host, install Zig and run

```sh
./script/profile-wasi --rounds 5 --repeat 5 >samples.jsonl
./script/summarize-wasi-profile samples.jsonl >summary.tsv
```

Set `wasi: true, wasi_profile: true` in the Ruby API and rebuild the worker.
Profiling defaults to off. The controller and worker exchange four small
synchronous messages on private pipes. No extra data crosses the guest
protocol. Compare with a separate run without profiling when measuring
latency. The loader hook adds a small amount of work to collect import metadata.

```ruby
# In a profiling session, after installing a trusted hello.wasm
result = vm.exec("/tmp/hello.wasm")
sample = vm.wasi_last_profile
if sample && sample[:complete]
  p sample[:phases_ns].transform_values { |ns| ns / 1e6 }
  p sample[:requests]
end
```

Only the most recent worker to return a status is retained. The sample is
immutable and includes the status, module size, transfer and MIR hit flags,
and controller monotonic timestamps in nanoseconds. Before the first result
or with profiling disabled the API returns `nil`. A rejected request or
cancelled connection can leave the previous sample in place. Use serial
commands and check `connected_ns` against your start time to correlate them.
Older workers and early failures can return incomplete profiles with
`unattributed` time. Do not treat missing phases as zero.

| Phase in `phases_ns` | Controller observation |
| --- | --- |
| `start` | Incoming vsock request to receipt of the START frame |
| `module` | START validation, cache lookup and any upload and retention |
| `validate` | Resource checks and worker pipe setup |
| `spawn` | The Process.spawn call |
| `startup` | Worker startup, input transfer and WASI bindings |
| `decode` | BinaryLoader entry through the host hook after section parsing |
| `instantiate` | Linking and instantiation including MIR work and the load sample |
| `execute` | Entry to return, proc_exit or trap, including guest requests |
| `exit` | Final runtime statistics and the worker EXIT frame |
| `cleanup` | Closing pipes, reaping the worker and trimming cached files |
| `sampling` | Time spent taking the four worker memory samples |

The phases sum to `finished_ns - connected_ns`. The controller measures
wall time including scheduling and pipe delays. The VM may defer code
preparation to execution. The hook does not isolate pure MIR decoding.
Per-operation `requests` aggregates include count, nonzero replies,
request and reply payload bytes (including errno, excluding frame headers)
and round-trip `wait_ns` for the guest exchange. These waits are **inside**
execution for the bundled worker. Local WASI calls never reach the guest.
No paths, arguments, environment or payload contents are retained.

The controller samples the blocked child at `memory.before_load`,
`after_decode`, `before_execute` and `after_execute`. The last sample
precedes final statistics and teardown. Missing or inaccessible OS
counters produce `nil`. Values are bytes, separate from logical VM counters.

- macOS uses `proc_pid_rusage` for `rss_bytes`, `footprint_bytes` and
  `peak_footprint_bytes` (lifetime maximum so far).
- Linux uses `/proc/PID/status` for `rss_bytes` and `peak_rss_bytes`
  (VmRSS and VmHWM). RSS and physical footprint have different accounting.

### Compare the native MIR JIT in WASI workers

See the [four-way comparison](docs/kwwasi-native-jit.md) for the timings,
worker memory and the loop shapes that ran natively. To reproduce on Apple
Silicon, use a Spinel build of the host, Zig and a trusted Alpine guest.
Leave `WARDITE_MIR_JIT` and `WARDITE_TRACE` unset in the parent shell.

```sh
./script/profile-wasi-jit --trace >native.jsonl
./script/profile-wasi-jit --rounds 4 --repeat 5 >samples.jsonl
./script/summarize-wasi-jit native.jsonl samples.jsonl >summary.tsv
```

Pass `--unspin /path/to/unspin` to both profiling commands to use that checkout's
`build/bin/unspin-vm` for the kernel and the workers. This comparison uses
`Session#exec` over kwtty. It does not time the unspin CLI or resident agent.

The driver crosses worker JIT off/on with MIR reuse off/on. Both settings
reuse settled module uploads after the first invocation. Each timed
condition starts two fresh VMs per round, one for wall time and one for
phase and memory measurements. Both launch each worker via `/usr/bin/env`.
The JIT setting applies only to the worker. The kernel and kwemu JITs
stay off. Four rounds balance the order of the four conditions.

Only `--trace` redirects worker stderr and counts native loop exits.
It runs one first use and one repeat in a separate guest per condition.
Check the function numbers as well as the counts. A library routine may
run natively while the main loop stays interpreted. `jit_code_bytes`
includes generated code even for loops that the command never enters.

### Inspect WASI worker memory

Each WASI command runs in a short-lived process. A single poll can miss
the entire command, so the bundled worker reports Wardite counters to
the controller after loading and just before exit. The controller never
forwards these private messages to the guest.

```ruby
# Inside Wardite::Unkernel.boot(wasi: true, wasi_cache: true), after
# installing a guest command as in the example above
vm.exec("/tmp/hello.wasm")
stats = vm.memory_stats.fetch(:kwwasi)
p stats[:cache]
p stats.dig(:workers, :last_exit)
```

| Field under `:kwwasi, :workers` | Meaning |
| --- | --- |
| `:active` | Worker invocations in progress, including startup and cleanup. |
| `:at_load` | Load-time samples for active workers that reported one. Memory growth and lazy MIR preparation after load are absent from these samples. |
| `:last_exit` | Most recent pre-exit sample, or `nil` until one arrives. Normal return, `proc_exit` and traps report it. A load failure, a killed worker or a legacy worker can leave the previous sample in place. |

Each sample includes the same fields as `:kernel`, plus `mir_cache_hit`.
For a cache hit, `mir_cache_entry_bytes` refers to a file that can already
appear in `:cache`. The worker's `mir_cache_buffer_bytes` measures retained
decoder data at the sampling point. The controller keeps only counters
after the process exits. The VM, cache and workers are sampled independently.
Run `./script/test-wasi` with and without `--cache` to check both paths.

## Share one directory read-only

```sh
./run alpine --share ./docs --exec ls /mnt/host
./run alpine --share ./docs --console
```

`share: "/absolute/path"` is also available in the Ruby API. Pass an absolute
`share_target:` to create and mount at a different guest directory. By default
the controller runs `kwbox 9p host /mnt/host ro` as guest root over kwtty and serves
9P2000.L on vsock port 564. In console mode wait for the mount message.
The guest can read all ordinary files in this directory that the controller
can open. Share only a directory intended for the guest. The server walks
one name at a time with `openat` and `O_NOFOLLOW`, omits symbolic links
and special files, and rejects mutating requests. Guest caches can delay
the visibility of host edits.

This option uses Fiddle, IO and `Dir.for_fd`. Run `./script/test-share`
to check a multi-packet read, live host additions and denied writes.

## Enable IPv4 networking

```sh
# Install the optional build dependencies on macOS with brew install libslirp pkgconf
./run alpine --net --exec ip -4 addr show dev eth0
./run alpine --net --console
```

The guest Linux TCP/IP stack sends Ethernet frames through kwnet. The
controller completes TCP/UDP checksums and splits large TCP segments.
A small helper uses libslirp 4.9 or newer to provide user-mode networking
and DHCP. Responses wake Linux through IRQ 2. The first run compiles the
helper with a C compiler and pkg-config. No TAP interface is required.

Applications that bundle a prebuilt helper can pass
`net: true, kwnet_path: "/path/to/kwnet"` to `Wardite::Unkernel.boot`.
An explicit path skips source lookup and compilation. A missing or
non-executable helper fails startup. The path alone does not enable networking.

Networking defaults to off. Only enable it for a trusted guest. It can
reach networks available to the host. The default `--net` (`net: true`)
disables libslirp's host loopback alias. The Ruby option `net: :loopback`
also exposes host loopback services through 10.0.2.2. The integration
test `./script/test-net` uses this option with a temporary HTTP server
on 127.0.0.1 and checks DHCP, the DNS configuration and HTTP over TCP.
It does not need a public endpoint. IPv6 is out of scope.

The Ruby API accepts `net: true, forwards: { 8080 => 80 }` to accept TCP
connections at 127.0.0.1:8080 and pass them to the guest DHCP address
on port 80. Multiple ports are allowed. A bind failure aborts startup and
releases all listeners. This does not enable the host loopback alias for
outbound guest traffic. Forwarding is off by default. Run `./script/test-forward`
to check a guest echo server, a conflicting port and teardown.

### Restrict the host network backend

With `net: true`, the controller chooses a backend for **each** boot or
restore. Only the presence of the NIC is saved. Supply the backend and
rules again on restore, as the default `:slirp` permits outbound traffic.

- `net_backend: :drop` keeps the NIC and discards every guest Ethernet
  frame on the host. It starts no helper and accepts no port forwards.
  Management commands over vsock still work. There is no DHCP server.
- `net_backend: :restricted` keeps DHCP and explicit `forwards:` bindings
  to the guest. It disables normal outbound access, libslirp DNS and the
  host loopback alias. By default the guest has no outbound TCP services.

For each permitted service, start a host proxy listening on a Unix stream
socket in a private directory. Map its exact virtual IPv4 address and TCP
port to the absolute socket path. This example assumes a running proxy.

```ruby
routes = { ["10.0.2.100", 443] => "/path/to/private/api.sock" }
Wardite::Unkernel.boot(net: true, net_backend: :restricted, guest_forwards: routes) do |vm|
  raise "proxy unavailable" unless vm.exec("nc", "-z", "-w", "5", "10.0.2.100", "443").success?
end
```

Addresses `10.0.2.32` through `10.0.2.254` avoid the reserved aliases and
DHCP pool. The proxy owns the upstream destination and any name or TLS
checks. Keep the socket path under host control for the entire session.
The helper checks socket files and registers all routes before the VM starts.
It connects to the proxy only when the guest opens a connection. An invalid
route, failed bind or missing restricted-mode acknowledgement aborts startup.

Linux keeps its interface, routes and neighbor cache across restore. When
switching from `:drop`, configure the guest address and let pending ARP
lookups finish before saving. Run `./script/test-restricted` for a local
drop-to-restricted restore, denied connections and inbound TCP forwarding
with an empty allowlist.

### Resolve approved names and switch transports

For the Alpine command API, `network_relay:` manages the guest DNS listener,
host TCP proxies and snapshot handoff. Build the [companion Spinel guest
agent](https://github.com/udzura/unspin-images/tree/2598ef46f75ea9aeacb9a54589c8f4aff04b3574/agent)
with `script/build-guest unspin-agent`. Pass its path on the host. Use a
trusted image and binary. The controller uploads the agent, checks the
readback and launches its network subcommand as root.

```ruby
agent = "/path/to/unspin-images/build/unspin-agent"
setup = { agent: agent, via: :vsock, allow: [["api.example.org", 443], ["build.example.org", 443]] }
runtime = { agent: agent, via: :slirp, allow: [["api.example.org", 443]] }

Wardite::Unkernel.boot(net: true, network_relay: setup) do |vm|
  # Provision the builder here. The caller shuts it down immediately after saving.
  vm.snapshot("ready", resume_network: false)
end

Wardite::Unkernel.boot(net: true, restore: "ready", network_relay: runtime) do |vm|
  puts vm.exec("nslookup", "api.example.org").stdout
end
```

Supply exact lowercase ASCII hostnames and integer TCP ports. An empty
`allow: []` denies all outbound services. The relay owns `net_backend:`
and `guest_forwards:`. Inbound `forwards:` require `via: :slirp`.

- The guest uses `127.0.0.53:53` for both UDP and TCP. The host answers
  single-question DNS messages over vsock port 1053 (4096 bytes maximum).
  Approved IN A queries return a virtual address with zero TTL. AAAA
  queries for those names get no records. Unknown names get NXDOMAIN.
  No guest question is passed through to a public resolver.
- With `:vsock`, Ethernet is dropped. The agent binds temporary addresses
  on `lo` and forwards TCP over vsock port 1054. The host checks the
  virtual address and port on each connection, including direct vsock
  requests. The guest supports up to 256 listeners.
- With `:slirp`, restricted libslirp maps each allowed pair to its own
  private Unix listener on the host. Both transports use the same TCP
  connector. It resolves the authorized name for each connection, rejects
  special-use IPv4 results (including mixed public/private answers) and
  connects to a checked numeric address. The payload passes through
  unchanged. This controls TCP destinations only. It does not authenticate
  TLS names or enforce HTTP Host headers on shared servers.
- A trusted embedder can replace the connector with `connect:`, a callable
  taking the authorized name and port and returning a connected stream.
  That callback takes responsibility for upstream address checks.

Snapshots require a new relay configuration at restore. Only the virtual
address allocation survives in the manifest. Retired names keep their
addresses reserved so cached IPs cannot reach a different service. The
pool holds 223 distinct names over the lifetime of a snapshot lineage.
A live save stops listeners and connections, removes temporary addresses
and restarts the source on success or failure. Use `resume_network: false`
only for a disposable source. Existing TCP connections do not migrate.

Run `UNSPIN_AGENT=/absolute/path/to/unspin-agent ./script/test-network-relay`
for a local test with two loopback origins and two restores. No public DNS
or internet service is required.

## Display and input

```sh
# On macOS, install the optional viewer dependencies with brew install sdl2 pkgconf
./run alpine --display --exec glimmer --test 10 --no-sound
./run alpine --display --console
```

The SDL2 window displays kwfb at 640×480 by default. Linux attaches its
framebuffer when a program opens /dev/fb0. The console shell still uses
the terminal. During the test, focus the window and press keys or move
the mouse. The command prints the events on exit. Close the guest with
poweroff in console mode. Closing the viewer alone leaves the guest running.

The default `--pointer auto` sends motion, buttons and wheel to the tablet
when it is open, falling back to the relative mouse. Xorg can open both.
Use `--pointer relative` for games, `--pointer absolute` for tablet-only
input or `--pointer both` to inspect both devices in glimmer. The Ruby
option is `pointer: :auto`. The display mask still reports every open device.
Tablet motion is paced independently of video at up to 60 Hz. A key,
button, wheel or focus change flushes the latest position immediately.
Relative motion and diagnostic `both` mode bypass this limit.

For an Alpine desktop with Xorg and a tablet, try
`./run alpine --display --data /path/to/kwdata.ext4 --xkb-cache --host-cursor`
and then start the desktop normally. The Ruby option is `host_cursor: true`.
SDL's native pointer moves immediately, independently of frame delivery.
For this boot only, the host bind-mounts a wrapper inside the guest that
starts `/usr/bin/Xorg` with `-nocursor`. The regular host arrow stays visible
over text and resize handles. Clicks and painting still run through Xorg.
Omit this option for guest cursor shapes, relative games or a non-Xorg UI.

The controller requests at most one frame at a time. The VM reads the
current XRGB8888 or ARGB8888 buffer, including its row stride, and queues
kwinput keyboard, relative mouse and absolute pointer events on IRQ 5.
The viewer keeps at most one frame request outstanding. It requests up to
30 frames per second, or 60 for 250 ms after input. Actual refresh depends
on guest execution and transfer time. Consecutive pointer motions share a
packet while retaining total relative movement and the last absolute
position. A pending input interrupt can defer a screen copy by one host poll.
With a framebuffer attached, the VM also checks the device pipe at task
switches and scheduler yields. These checks raise IRQ 5 on input and leave
framebuffer transfers to the regular clock and idle polls.

The first frame after each attach is sent in full. Later replies carry
only changed runs of scanlines (including stride padding), an empty
acknowledgment for an unchanged screen, or a full frame when smaller.
The VM still reads the guest buffer on every request. The controller
keeps immutable complete pixel snapshots and the viewer updates the
corresponding SDL texture rows before presenting once.

With `display: true` the Ruby API exposes `linux.display.mode` (width,
height, stride, fourcc), `pixels` and `key(code, down)` using Linux evdev
key codes. Run `./script/test-display` for an SDL dummy-driver test of
the guest's color pattern and keyboard input without opening a window.

## Alpine boot times

On this machine, Alpine Linux 3.24.4 took **25.0× as long** to reach the shell on CRuby as on Spinel. Enabling YJIT cut the CRuby time by **35%**. Each row is [one successful run](docs/results/alpine-timings.jsonl) in a fresh process. All times are in seconds.

| Runtime | Launch to prompt | Prompt to `uname` output | Launch to exit |
| --- | ---: | ---: | ---: |
| CRuby 4.0.9 | 240.553 | 3.931 | 319.941 |
| CRuby 4.0.9 + YJIT | 155.751 | 2.595 | 208.021 |
| Spinel a64542970 | 9.612 | 0.133 | 11.633 |

The largest gap was between Linux starting `/init` and the first shell prompt. That interval took 224.86 s on CRuby, 146.38 s with YJIT and 5.90 s on Spinel.

- **Host** — Apple M3 Pro, 36 GB RAM, macOS 27.2.1 on AC power with Low Power Mode off.
- **Guest** — Linux 7.3.8+ aarch64, one CPU, 128 MiB RAM, read-only Alpine image, networking off.
- **Wardite 1.4.1** — One MIR worker, two Spinel workers, no MIR cache or startup snapshot. The Wardite and kwemu JITs were off in all runs. Only the YJIT row enabled Ruby's JIT. OS file caches were left intact.

### Reproduce the measurements

From the repository root, use CRuby 4.0.9 built with YJIT and the Spinel build tools listed above. Allow about nine minutes on the test machine, plus initial setup. Run the three hosts one at a time in the original order.

```sh
ruby -v
ruby --yjit -v
pmset -g | grep lowpowermode
./run --runtime cruby alpine --measure
./run --runtime spinel alpine --measure
./run --runtime yjit alpine --measure
pmset -g | grep lowpowermode
```

The [measurement driver](script/measure.rb) starts a monotonic clock immediately before launching the host. Downloads, checksum verification and compilation finish before timing starts. The first prompt is detected by the same terminal query (`ESC [ 6 n`) that triggers automatic input. The `uname` column measures from that prompt to the output of `uname -srm`. The total includes checking the release, running `id`, echoing a marker, powering off the guest and waiting for the host to exit.

Both `--measure` and `./script/test` use Ruby to check the transcript and exit status with a 600-second timeout per guest. Successful runs append a record to `build/timings.jsonl`. Event times are relative to launch, so subtract `prompt` from `uname` to get the response time. Logs in `build/` are replaced on each run of the same guest and runtime.

The original samples used [commit 496afbc](https://github.com/udzura/wardite-unkernel/commit/496afbceae5f3c9015ef7bed7f3cb6c9b9c363fc) with a local copy of the host for CRuby. That copy replaced the Spinel-only guard with `require "wardite/wasi"`. The original external Python timer used the same event boundaries as the Ruby driver. Its `ruby` label corresponds to `--runtime cruby`.

## Reuse Xorg keymaps on Alpine

Start with a data disk that already has Xorg, xkbcomp and xkeyboard-config
installed. The stock Alpine image does not contain a desktop.

```sh
./run alpine --display --data /path/to/kwdata.ext4 --xkb-cache --console
```

After the host reports that the cache is enabled, start the desktop as
usual. The Ruby option is `Wardite::Unkernel.boot(display: true, data: path,
xkb_cache: true)`. This opt-in step runs a setup script as guest root. Two
guest bind mounts keep the packaged compiler available and put a wrapper
at `/usr/bin/xkbcomp` until shutdown. Leave the flag off to use the original
compiler at the next boot.

The wrapper recognizes Alpine Xorg's root invocation for display `:0`.
It saves successful binary keymaps in the guest's private
`/var/cache/wardite-xkb` directory. Subsequent calls check the source on
stdin, arguments, compiler and APK database metadata, and the names, sizes,
mtimes and change times of the XKB tree. A matching entry is copied
to `/var/lib/xkb/server-0.xkm`. Other invocations and custom include paths
go to the original compiler. Avoid upgrading XKB packages while the bind
mounts are active. Boot without the flag for package maintenance.

Inspect `/run/wardite-xkb/events` inside the guest to see misses and hits.
The first use pays for both the metadata scan and compilation. This helps
repeat starts and does not speed up rendering after the keymap loads.
Run `./script/test-xkb-cache /path/to/kwdata.ext4` with the guest stopped
to exercise hit, invalidation and failure cases on a temporary disk copy.

## Experimental kwemu JIT

```sh
./run alpine --kwemu-jit --measure
./run alpine --kwemu-jit --exec uname -m
./script/test-jit
```

Use `kwemu_jit: true` with `Wardite::Unkernel.boot`. This is off by default.
The guest translates hot AArch64 blocks into Wasm. Wardite prepares each
module using the kernel memory and table, then installs its `f` export
over a stub. Freeing a block restores the stub. A compilation error leaves
the table unchanged and reports failure to kwemu. The host advertises
memory32 and table support only. Wardite's own native MIR JIT stays off.

The console log includes compile, failure and free counts on shutdown.
Compare with the same workload without `--kwemu-jit` since compiling and
calling short blocks can cost more than interpreting them.

## How it works

The standard Wardite CLI does not provide the kernel-specific imports. [The host](lib/wardite/unkernel/host.rb) supplies `env.memory`, the `unkernel` functions and the WASI Preview 1 calls used by this kernel. It reads the command line and initramfs from custom sections, then calls `_start`.

The [reference host](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/js/core/kernel.ts#L1267-L1293) switches tasks with JavaScript Promise Integration. Here, each task runs in a Ruby `Fiber` on the same Wardite instance. `wasm_switch_to` parks the current fiber. The host resumes an existing task or starts one at `ret_from_fork`.

The default host runs one CPU with 128 MiB of guest RAM. Alpine uses synchronous read-only block I/O. Use a data disk to keep files across cold boots or [save a session](#save-and-resume-a-session) to resume its running processes. The [two-CPU host](#two-cpu-host) is opt-in. Audio, physical devices and the Wardite JIT are disabled or unsupported. The host implements only the interfaces exercised by these guests.

## Pinned inputs and license

Copyright 2026 Uchio Kondo.

The host code is licensed under [Apache-2.0](LICENSE). The upstream projects and downloaded images retain their own licenses.

- The standalone host pins [Wardite `3917f8a`](https://github.com/udzura/wardite/commit/3917f8a9be062e6477b88c1c637b42ef725c13ef). The development package temporarily tracks Wardite `main` for `memory_stats` and `linked_memory_stats` until the next release. The original timings above used Wardite 1.4.1.
- [Spinel 77dfbc208](https://github.com/matz/spinel/tree/77dfbc2081cee73957a1446cab9279d935549f6a) with Prism 1.9.0 and RBS 4.3.0.
- [unkernel v0.3.0-261211-8c60aa6](https://github.com/pithings/unkernel/releases/tag/v0.3.0-261211-8c60aa6) with Linux 7.3.8+ and optional Alpine 3.24.4. See [upstream third-party notices](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/THIRD-PARTY.md).

### Device events

The VM submits kwdata requests asynchronously and checks completions at
kernel clock reads and in WASI `poll_oneoff`. Replies wake the same wait
as stdin. Only the VM thread accesses guest memory. It scatters read data,
writes the status at request offset 28, queues the pointer for
`wasm_driver_block_reap` and sets IRQ bit 3. A separate pipe writer keeps
large replies from blocking the process that accepts new requests.
Run `ruby test/cruby/link_test.rb` for partial packets, error status and IRQ tests.
