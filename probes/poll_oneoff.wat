(module (import "wasi_snapshot_preview1" "poll_oneoff" (func $poll (param i32 i32 i32 i32) (result i32)))
 (memory (export "memory") 1)
 (func (export "probe") (result i32)
  i32.const 16 i32.const 1 i32.store
  i32.const 0 i32.const 48 i32.const 1 i32.const 80 call $poll))
