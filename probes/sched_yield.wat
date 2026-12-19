(module (import "wasi_snapshot_preview1" "sched_yield" (func $f (result i32)))
 (func (export "probe") (result i32) call $f))
