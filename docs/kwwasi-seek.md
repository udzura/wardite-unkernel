# Backward seeks and buffered file closes in kwwasi

On wardite-unkernel `d38c46d`, a Spinel worker exited with status 134 and
`kwwasi: bignum too big to convert into 'long'` when a WASI command sought
backwards. Closing a partially read stream could trigger the same failure.
Both cases reproduced with the cache enabled and disabled. A CRuby worker
ran the same Wasm successfully.

## Why closing a file can seek

In the Alpine guest, a wasm32-wasi program read one line of `/proc/meminfo`
using `fgets` and then called `fclose`. The C library had read 1,024 bytes
into its buffer and returned 28 bytes to the caller. When flushing the
input stream on close, it tried to move the underlying file position back
by the 996 unread bytes.

The controller observed the following requests with the fixed Spinel worker
and with CRuby. The original Spinel worker stopped after `READ`, before
the guest received `SEEK`.

```text
READ  fd=4                        -> 1024 bytes
SEEK  fd=4  SEEK_CUR  offset=-996 -> position 28
CLOSE fd=4                        -> success
```

Reading to EOF left no buffered input to rewind. A direct
`lseek(fd, -1, SEEK_CUR)` after reading two bytes of `/etc/alpine-release`
isolated the failure from stdio. The old worker failed before sending the
seek request to Linux. A positive delta of one returned position three.

## Where the conversion failed

1. Wardite [boxes the i64 argument](https://github.com/udzura/wardite/blob/efbde27d2a351e0034b03c4da12ecda005094fe4/lib/wardite/value.rb#L15-L19)
   as a 64-bit pattern. For a delta of `-1`, `value` is `18446744073709551615`.
2. [WasiProgram#bind](../lib/wardite/unkernel/wasi_program.rb) called
   `arg.value.to_i` for every argument. Spinel generated a call to
   [sp_poly_to_i_meth](https://github.com/matz/spinel/blob/2fd3bb6c2de760604359e48ec71d78b7be4b95f2/lib/sp_poly_cold.c#L10460-L10481)
   while building the integer array. That conversion raises `RangeError`
   for the boxed big integer, before dispatch or serialization. The worker
   reports this exception as exit status 134.
3. The worker now uses [I64#value_s](https://github.com/udzura/wardite/blob/efbde27d2a351e0034b03c4da12ecda005094fe4/lib/wardite/value.rb#L335-L341)
   for the signed delta of `fd_seek` before conversion. The
   [request encoder](../lib/wardite/unkernel/wasi_files.rb) writes the
   signed little-endian delta expected by the
   [guest](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/guest/src/kwwasi.c#L925-L933).
   The wire layout, unsigned result position and other WASI arguments stay
   unchanged.

## Regression checks

Run from the repository root with Zig and WABT on PATH.

```sh
./build.sh
./script/test-wasi-worker
./script/test-wasi
./script/test-wasi --cache
```

The [worker test](../script/test-wasi-worker) passes `-1` and both signed
64-bit limits through a real Wasm import and checks the request bytes
against a simulated guest. The [Alpine test](../test/wasi/seek.c) closes
the partially read stream, seeks from the end and current position of a
regular file, checks the next byte and expects `EINVAL` for a seek before
the start. The cached run repeats the probe after a MIR cache hit.
