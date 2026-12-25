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

Run `spin test` for the package entry point, `./script/test-unit` for the CRuby
tests and `./script/test-embed` for two boots in one standalone application.
The existing `./run` command builds its own pinned toolchain independently.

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
guest, kernel, root image and networking mode. Host port forwards can
change. External connections need to reconnect. An active kwtty command
can be saved once its input has reached the guest. Only the source sends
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

### Cache repeated WASI commands

`--wasi-cache` enables both WASI and caching. In Ruby pass
`wasi: true, wasi_cache: true` and call `vm.wasi_cache_stats` for upload,
transfer hit and MIR hit counts and retained module bytes. Run
`./script/test-wasi --cache` to check reuse and invalidation.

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
See the [guest command timings and reproduction steps](docs/kwwasi-performance.md).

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

This is a single-CPU experiment with 128 MiB of guest RAM. Alpine uses synchronous read-only block I/O. Use a data disk to keep files across cold boots or [save a session](#save-and-resume-a-session) to resume its running processes. SMP, audio, physical devices and the Wardite JIT are disabled or unsupported. The host implements only the interfaces exercised by these guests.

## Pinned inputs and license

Copyright 2026 Uchio Kondo.

The host code is licensed under [Apache-2.0](LICENSE). The upstream projects and downloaded images retain their own licenses.

- The standalone host pins [Wardite `efbde27`](https://github.com/udzura/wardite/commit/efbde27d2a351e0034b03c4da12ecda005094fe4). The development package temporarily tracks Wardite `main` for `memory_stats` and `linked_memory_stats` until the next release. The original timings above used Wardite 1.4.1.
- [Spinel 2fd3bb6c2](https://github.com/matz/spinel/tree/2fd3bb6c2de760604359e48ec71d78b7be4b95f2) with Prism 1.9.0 and RBS 4.0.1.
- [unkernel v0.3.0-261211-8c60aa6](https://github.com/pithings/unkernel/releases/tag/v0.3.0-261211-8c60aa6) with Linux 7.3.8+ and optional Alpine 3.24.4. See [upstream third-party notices](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/THIRD-PARTY.md).

### Device events

The VM submits kwdata requests asynchronously and checks completions at
kernel clock reads and in WASI `poll_oneoff`. Replies wake the same wait
as stdin. Only the VM thread accesses guest memory. It scatters read data,
writes the status at request offset 28, queues the pointer for
`wasm_driver_block_reap` and sets IRQ bit 3. A separate pipe writer keeps
large replies from blocking the process that accepts new requests.
Run `ruby test/cruby/link_test.rb` for partial packets, error status and IRQ tests.
