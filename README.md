# wardite-unkernel

Boot Linux from [unkernel](https://github.com/pithings/unkernel) on [Wardite](https://github.com/udzura/wardite), a WebAssembly runtime written in Ruby. [Spinel](https://github.com/matz/spinel) compiles Wardite and the Ruby host into one native executable.

The host runs the official `unkernel.wasm` unchanged. It uses Ruby fibers for Linux task switches and can boot either the bundled BusyBox shell or a read-only Alpine Linux image.

[日本語の手順と検証記録](docs/verification-ja.md) · [Host source](host.rb) · [Alpine boot log](docs/results/alpine.log)

## Start a shell

Tested on Apple Silicon macOS with Xcode Command Line Tools. Building uses `make`, Clang, `curl`, `tar` and `shasum`. The first run needs an internet connection and can take a few minutes.

```sh
git clone https://github.com/udzura/wardite-unkernel.git
cd wardite-unkernel
./run alpine --console
```

At the **guest prompt**, try these commands. The last one powers off the guest.

```console
~ ⇒ uname -srm
Linux 7.3.8+ aarch64
~ ⇒ cat /etc/alpine-release
3.24.4
~ ⇒ sudo poweroff -f
```

Use `./run base --console` for BusyBox. Its shell runs as root, so enter `poweroff -f` in the guest to quit. Closing stdin alone leaves the guest running.

## Repeat the boot checks

| Command | What it does |
| --- | --- |
| `./run base` | Boot the bundled initramfs, run `uname` and an echo check, then power off. |
| `./run alpine` or `./run` | Also mount Alpine and check the release and user identity. |
| `./script/test` | Check both transcripts and exit codes, with a timeout for each guest. The test driver uses Ruby. |
| `./build.sh` | Rebuild the native host with two compiler jobs. See `build/compile.log` for diagnostics. |

`./run` downloads missing inputs, verifies SHA-256 and builds the host on demand. Dependencies, images, test logs and the executable stay in `build/`. No sibling checkout, system-wide gem installation or Node.js runtime is needed to boot.

## How it works

The standard Wardite CLI does not provide the kernel-specific imports. [The host](host.rb) supplies `env.memory`, the `unkernel` functions and the WASI Preview 1 calls used by this kernel. It reads the command line and initramfs from custom sections, then calls `_start`.

The [reference host](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/js/core/kernel.ts#L1267-L1293) switches tasks with JavaScript Promise Integration. Here, each task runs in a Spinel `Fiber` on the same Wardite instance. `wasm_switch_to` parks the current fiber. The host resumes an existing task or starts one at `ret_from_fork`.

This is a single-CPU experiment with 128 MiB of guest RAM. Alpine uses synchronous read-only block I/O. Guest changes are temporary. Networking, SMP, snapshots, graphics, audio, physical devices and the kwemu and Wardite JITs are disabled or unsupported. The host implements only the interfaces exercised by these guests.

## Pinned inputs and license

Copyright 2026 Uchio Kondo.

The host code is licensed under [Apache-2.0](LICENSE). The upstream projects and downloaded images retain their own licenses.

- [Wardite 1.4.1](https://github.com/udzura/wardite/tree/v1.4.1) from RubyGems.
- [Spinel a64542970](https://github.com/matz/spinel/tree/a6454297079f25e7d1d4d0d094ffdd45b3d9ac0b) with Prism 1.9.0 and RBS 4.0.1.
- [unkernel v0.3.0-261211-8c60aa6](https://github.com/pithings/unkernel/releases/tag/v0.3.0-261211-8c60aa6) with Linux 7.3.8+ and optional Alpine 3.24.4. See [upstream third-party notices](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/THIRD-PARTY.md).
