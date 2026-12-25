# Guest WASI command timings

The CPU-heavy test took 79 ms through kwwasi with a warm cache and
673 ms as an AArch64 executable in the same Alpine VM. Small commands
and a file-heavy test finished sooner as AArch64 executables in this run.
The worker still starts a process on each invocation, and every file
request crosses vsock and runs in the guest.

## Results

Each cell is the median wall time in milliseconds for trials 1–7.
The two AArch64 columns give the controls for the two separate VMs.
The option only affects WASI commands.

| Workload | AArch64, cache off VM | WASI, cache off | AArch64, cache on VM | WASI, warm cache |
| --- | ---: | ---: | ---: | ---: |
| Decode 64 rows | 53.6 | 76.2 | 51.9 | 63.8 |
| Decode 32,768 rows | 685.0 | 95.2 | 673.1 | 79.5 |
| Procfs, temporary files and polling | 114.6 | 176.9 | 106.1 | 141.5 |

Trial 0 records the first invocation separately. In the cache-enabled VM
the initial 64-row run took 81.9 ms and the initial file test took 180.6 ms.
Each includes one module upload and a cold MIR build. The 32,768-row run
uses the same module as the 64-row run, so even its trial 0 reused both
caches. The session recorded two uploads, 22 transfer hits and 22 MIR hits.
See the [96 raw samples](results/kwwasi.jsonl) for individual timings,
binary sizes and cumulative counters.

## Reproduce

Use the checkout's default Spinel VM and Zig on PATH. The driver compiles
the [computation](../test/wasi/compute.c) and [file test](../test/wasi/guest.c)
for both targets, installs them in each fresh VM and waits three seconds
for the file identities to settle. It rotates the six cases after each round
and checks stdout, stderr and exit status on every run.

```sh
./build.sh
./script/measure-wasi 7 >samples.jsonl
ruby -rjson -e '
  rows = File.readlines("samples.jsonl").map { |line| JSON.parse(line) }
  rows.reject { |r| r["trial"].zero? }.group_by { |r|
    r.values_at("name", "workload", "cache")
  }.each { |key, group| p [key, group.map { |r| r.fetch("elapsed_ms") }.sort.fetch(3)] }
'
```

The timer covers `Session#exec` through kwtty, including guest startup of
the command, module transfers, worker startup, I/O forwarding and exit.
It excludes VM boot, staging and the settling delay. These are elapsed
times from one machine, with no claim about CPU time or peak memory.
The synthetic rows are generated in memory. The file test reads
`/proc/net/tcp`, enumerates `/proc`, tests file operations in `/tmp`,
polls a descriptor and requests a 2 ms sleep. Neither test runs unspin-agent.

Measured on Apple M3 Pro, macOS 27.3.1, low power mode off before and after,
Ruby 4.0.8, Wardite 1.5.0, Spinel 2fd3bb6c2 (`-O2 --jobs=2 --split-parts=6`),
Zig 0.17.1 (`-O2 -s -static -mcpu=generic`), Alpine from unkernel 8c60aa6.
No network, persistent disk, host share or kwemu JIT. The measured build
used the installed Spinel compiler at the same revision as `build.sh`.
