# kwwasi execution time and worker memory

On this Apple M3 Pro, reusing MIR and the module reduced a repeated
96 × 96 integer scan from 101.1 to 87.0 ms and the procfs reader from
111.4 to 84.8 ms. The same procfs program took 62.4 ms as an
emulated AArch64 executable. For this short command the guest round trips
and startup costs outweigh the benefit of running Wasm in a host process.

## First invocation and reuse

The times below are milliseconds around `Session#exec` **with profiling
off**. Each cell gives the median across five fresh Alpine VMs. For repeats,
each VM contributes its median of five runs. The [full summary](results/kwwasi-phase2.tsv)
includes the range across VMs, all phases and the paired profiling controls.

| Repeated command | AArch64 | Both off | Transfer only | MIR only | Both |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fixed-point scan | 658.3 | 101.1 | 100.7 | 88.6 | 87.0 |
| Procfs reader | 62.4 | 111.4 | 109.1 | 86.9 | 84.8 |
| Width zero | 49.8 | 84.8 | 83.6 | 73.0 | 70.7 |
| Scan + 1 MiB | 658.3 | 110.8 | 100.6 | 98.2 | 87.6 |

The WASI service is enabled. “Off” means both caches are disabled.
AArch64 runs the ELF build in the cache-disabled VM. The padded row uses
the same ELF as the scan. Only the Wasm version gets a 1 MiB custom section.
Width zero runs the same scan module without its loop, after it has run once.

| First command per module | Caches off | Transfer only | MIR only | Both |
| --- | ---: | ---: | ---: | ---: |
| Fixed-point scan | 102.6 | 103.2 | 107.5 | 106.7 |
| Procfs reader | 112.8 | 113.3 | 126.7 | 127.0 |
| Scan + 1 MiB | 111.5 | 112.1 | 116.6 | 116.8 |

Building and writing MIR adds work to the first invocation. With both caches enabled the procfs
instantiation phase took 37.6 ms on the first run and 0.7 ms on reuse.
With MIR disabled Wardite can [defer function preparation](https://github.com/udzura/wardite/blob/c527e39a792bc6f4620a7bec4de287b81f1e1090/lib/wardite/efflorescence/vm.rb#L83-L110)
until execution. Compare load **and** execution when assessing MIR work.

The separate transfer cache had a larger effect on the padded file.
Keeping MIR on, its module phase fell from 9.88 to 0.03 ms
with transfer reuse. For the 22,383-byte original it fell from
1.65 to 0.03 ms. A hit still sends the module to the new worker.

## Where the time went

These are **profiled** repeats with both caches enabled, in ms.
Each column is a separate median. The wait column is included in execution.
The [phase definitions](../README.md#profile-a-wasi-command) cover validation,
sampling, worker exit and cleanup as well. Per-invocation accounting is checked
before writing a sample.

| Command | Total | Before connect | START | Module | Spawn + startup | Decode | Instantiate | Execute | Of which guest wait | After cleanup |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Width zero | 70.50 | 48.35 | 4.38 | 0.03 | 8.15 | 0.20 | 0.49 | 5.22 | 2.73 | 3.49 |
| Fixed-point scan | 87.30 | 47.91 | 4.45 | 0.03 | 8.33 | 0.20 | 0.50 | 21.50 | 2.80 | 3.46 |
| Scan + 1 MiB | 88.14 | 48.34 | 3.91 | 0.03 | 8.60 | 0.73 | 0.51 | 21.31 | 2.73 | 3.39 |
| Procfs reader | 85.13 | 47.61 | 4.70 | 0.03 | 8.16 | 0.28 | 0.70 | 19.11 | 15.55 | 3.38 |

“Before connect” includes kwtty dispatch, guest command startup and the
request to open the kwwasi vsock connection. “After cleanup” ends when
kwtty returns the result. Neither measures one-way vsock latency.
Even at width zero, the first interval took 48.4 ms. Starting the worker,
sending its inputs and binding WASI took another 8.1 ms.

The procfs reader made 18 guest requests (4 fdstat, 3 openat, 7 read,
3 close and 1 write). Their combined round trips took 15.5 ms,
82% of execution. The controller counts request and reply payloads,
including errno, and excludes frame headers. CPU time, pipe time and guest
kernel time cannot be inferred individually from this elapsed time.

### A closer look at guest dispatch

In a **separate** run, five more fresh VMs used both caches and profiling.
After a warm-up per workload, each VM ran five serial commands and one
`sh -ec` loop launching the same command five times. Both paths still
start a worker per invocation. Their order alternated between VMs.

For the repeated procfs singles, the controller reached [Tty#open](../lib/wardite/unkernel/tty.rb)
at 1.48 ms from the start of `exec` (vsock RESPONSE). It first observed
`input_sent?` becoming true at 46.91 ms (kwtty OPENED). The kwwasi request
arrived at 49.38 ms. These are separate medians over the same five VMs.
The median interval from RESPONSE to OPENED was 45.59 ms. This includes
guest command setup. Identifying the individual causes requires guest-side
timing.

The median elapsed time for each group of five, divided by five, was
88.8 ms per separate procfs command and 79.9 ms via the shell loop.
Width zero went from 75.4 to 64.2 ms. The loop still pays for shell work,
guest process creation and the worker. Do not count the entire pre-connect
interval as removable overhead.

## Worker memory

All values are MiB. The four boundary columns show macOS physical footprint.
Peak is the lifetime high-water mark through the last checkpoint. RSS is a
separate reading at that point. A new worker runs every command, including
cache hits. Final worker reporting and teardown occur after the last sample.

| Command | Caches, trial | Before load | After decode | Before execution | After execution | Peak | RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Fixed-point scan | Off, repeat | 6.1 | 7.7 | 15.8 | 51.8 | 51.8 | 58.6 |
| Fixed-point scan | Both, first | 6.1 | 6.4 | 27.9 | 60.0 | 60.0 | 67.1 |
| Fixed-point scan | Both, repeat | 6.1 | 6.3 | 7.0 | 39.7 | 39.7 | 46.2 |
| Procfs reader | Off, repeat | 6.1 | 9.5 | 29.1 | 65.7 | 65.7 | 72.5 |
| Procfs reader | Both, first | 6.1 | 6.5 | 34.6 | 66.8 | 66.8 | 78.1 |
| Procfs reader | Both, repeat | 6.1 | 6.5 | 7.7 | 41.3 | 41.3 | 48.0 |
| Scan + 1 MiB | Off, repeat | 7.0 | 9.0 | 16.8 | 52.9 | 52.9 | 59.6 |
| Scan + 1 MiB | Both, first | 7.1 | 8.4 | 29.9 | 62.2 | 62.2 | 69.2 |
| Scan + 1 MiB | Both, repeat | 7.0 | 8.4 | 9.0 | 41.8 | 41.8 | 48.4 |

After all three modules ran, transfer caching retained 1,143,288 bytes of
module data in the controller. MIR caching retained three MIR2 files
totalling 690,387 bytes on disk. These counters describe different resources
from the per-process OS samples. The padded file accounts for most of the
retained module bytes.

The VM process alone used 264.0 MiB before the timed sequence and
283.8 MiB after it with both caches, vs 263.8 and 283.1 MiB with both off
(medians of unprofiled VMs). These are point samples after staging and
after the final command, with no active worker.

The dispatch probe also read the logical `last_exit` counters outside the
timer. The procfs worker had 16.25 MiB of linear memory on both the first
call and a hit. Prepared functions changed from 110 to 61, with 49 pending
on reuse. These logical counters cannot account for the full OS footprint.

## Measurement design

- Five rounds × four cache settings × profiling off/on = 40 fresh VMs,
  run serially. Mode order rotated and the order within each pair alternated.
  Each VM ran 40 commands, for 1,600 checked results and 460 WASI traces.
  The other 460 WASI calls ran with profiling disabled. The 680 ELF calls
  ran entirely in the guest.
- We paired the five-trial medians from adjacent VMs in a round with identical
  cache mode and workload. For the 80 repeated WASI pairs, profiling on
  minus off had a median of +0.289 ms (range −9.965 to +4.476 ms).
  The four OS queries together took 0.063 ms at the median across traces.
  These runs include scheduler variation. The paired difference also includes
  the loader hook and private pipe handshakes.
- The harness checks program output, status, requested cache hits and
  available counters. The [scan](../test/wasi/escape.c) prints a checked
  integer. The [reader](../test/wasi/proc.c) parses `/proc/stat`,
  `/proc/meminfo` and `/proc/net/dev`. Neither runs unspin-agent or a database.
  Trial 0 is the first use of a module in a VM. Host filesystem caches stay
  intact. Timings exclude VM boot, kernel preparation, staging, the three-second
  file timestamp settling delay, and the unspin CLI and server.
- macOS 27.3.1 arm64, Apple M3 Pro, 36 GB, low power mode off before and
  after. Ruby 4.0.9, Zig 0.17.1, Spinel `77dfbc208`, Wardite `c527e39`,
  unkernel and Alpine `v0.3.0-261211-8c60aa6`. Prepared kernel WMIR.
  No kwemu JIT, native MIR JIT, idle GC, network, shared or persistent disk.
  The VM uses unspin's GC settings (65,536 KiB headroom, interval 16).
  Workers use their own restricted environment.

## Reproduce

The standalone build pins Wardite `3917f8a` and uses a different VM binary.
To exercise the same harness there, use Ruby, Zig and the default Spinel build.

```sh
./build.sh
./script/profile-wasi --rounds 5 --repeat 5 >samples.jsonl
./script/summarize-wasi-profile samples.jsonl >summary.tsv
```

The reported times used this checkout's controller and a source build of
[unspin](https://github.com/udzura/unspin/tree/63237d5e3b870f04e310d7c8f1026c759c7ed9a7)
for both the VM and worker. In a disposable checkout at that revision,
with its pinned toolchain on PATH, replace only the vendored worker source
so it can acknowledge the four checkpoints. Keep the unspin lockfile intact.

```sh
export APP=/absolute/path/to/unspin
export UNSPIN_HOME="$(mktemp -d)"
export UNSPIN_ACTIVITY_MONITOR_NAMES=0 SPINEL_WORKERS=2 WARDITE_MIR_WORKERS=1
unset WARDITE_KWEMU_JIT WARDITE_MIR_JIT
(cd "$APP" && spin vendor)
cp lib/wardite/unkernel/wasi_program.rb "$APP/vendor/packages/wardite-unkernel-0.4.1/lib/wardite/unkernel/"
(cd "$APP" && spin build unspin-vm -- -O2 --jobs=2 --split-parts=6)
./script/profile-wasi --unspin "$APP" --rounds 5 --repeat 5 >samples.jsonl
./script/summarize-wasi-profile samples.jsonl >summary.tsv
```

Results apply to this build, machine and workload. The unmodified unspin
binary at that revision predates these profiling checkpoints.
