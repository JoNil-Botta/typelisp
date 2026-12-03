# Thread and sync effect inventory

The raw integer-address and OS-handle APIs in `stdlib.thread` and
`stdlib.sync` require declaration-level `unsafe`. An `unsafe` block at an
internal call site is the local discharge of the stated proof, not permission
for a safe caller to pass an arbitrary address. The underlying seqcst atomic
externs, platform ABI symbols, allocation paths, and syscalls are unchanged.

## `stdlib.thread`

| Declaration set | Effect | Reason or safe proof |
| --- | --- | --- |
| `spawn-result-handle-or`, `spawn-result-clear-tid-addr-or`, `spawn-result-result-addr-or`, `spawn-result-thread-or` | unsafe | Project a native handle, raw cell address, or raw `Thread` from the spawn result. |
| `array-u8-addr`, `array-u64-addr`, `array-i64-addr`, `array-i32-addr`, `array-string-addr`, `array-i64-vec-addr` | unsafe | Erase a dynamic-array borrow's extent and lifetime into an integer. |
| `addr->mut-i32`, `addr->mut-i64`, `addr->mut-i64-vec`; `read-i32`, `write-i32!`, `read-i64`, `write-i64!`, `read-i64-vec`, `write-i64-vec!` | unsafe | Reconstruct or dereference a pointer; caller proves type, extent, alignment, initialization, and lifetime. |
| `linux-futex-wait`, `linux-futex-wait-for`, `linux-futex-wake`, `linux-monotonic-ms`, `linux-child-main`, `linux-wait-i32-change`, `linux-spawn`; `thread-windows-wait-started`, `thread-windows-spawn` | unsafe | Kernel or child entry consumes borrowed integer addresses, raw contexts, or caller-owned unbounded timespec storage. |
| `spawn`, `wait-for`, `join`, `linux-wait-for`, `thread-windows-wait-for`, `linux-join`, `thread-windows-join`; `handle-spawn-i64`, `handle-spawn-bool`, `handle-spawn-unit` | unsafe | Raw context/result and native thread-handle lifecycle; caller proves publication and single join. |
| `task-spawn`, `task-locked-row`, `task-acquire`, `task-wait-for`, `task-yield`, `task-detach`, `task-join` | unsafe | Typed task registry adapters: they publish caller-chosen result cells or trust the caller's task kind. Every token is validated by registry table lookup before native state is used. |
| `semaphore-create-handle-or`, `semaphore-create`, `semaphore-wait`, `semaphore-post`, `semaphore-close` | unsafe | Expose, use, or release an OS handle; caller proves live resource and close authority. |
| `thread-linux-backtrace-stack-set`, `thread-windows-create-thread`, `thread-windows-wait-single`, `thread-windows-close-handle`, `thread-windows-create-semaphore`, `thread-windows-release-semaphore` | unsafe | Raw pointer or OS-handle foreign ABI. |
| Generated `(handle T).spawn`, `wait-for`, `join`; `spawn-string`, `spawn-i64-vec`, `spawn-box-i64`, `wait-for-string`, `wait-for-i64-vec`, `wait-for-box-i64`, `join-string`, `join-i64-vec`, `join-box-i64` | safe | Direct nullary closures are compiler-checked. Private result cells have a spanning atomic owner and worker publication precedes join. A typed handle carries only a registry token: wait and join check it by table lookup (slot, generation, family, task kind) under the registry lock before touching native state, so forged, copied, stale and other-kind tokens fail stably and exactly one join succeeds. The adapter call is locally unsafe. |
| `spawn-result-ok?`, `join-result-value-or`, generated `join-value-or`, `i64-vec-copy`, `linux-clone-flags`, `linux-wait-retry?`, `count-byte-bits`, `count-affinity-bytes` | safe | Enum/scalar inspection, owned copying, or pure arithmetic; no raw resource is trusted. |
| `linux-default-worker-count`, `thread-windows-default-worker-count`, `default-worker-count`, `thread-windows-active-processor-count`, `thread-windows-switch-to-thread`, `thread-linux-runtime-init` | safe | Fixed OS query or TLS setup; raw scratch storage is private, bounded, and live for the call. |
| `linux-exit-current`, `test-fail`, `test-assert`, `test-assert-i64-eq`, `test-assert-semaphore-err` | safe | No caller-supplied address/handle is dereferenced; test assertions and termination are not memory-safety adapters. |

`thread-windows-entry` has type `(CFunc unsafe-non-null (-> i64 i64))`.
The unsafe `CreateThread` adapter accepts that exact type, preserving the effect
while passing its code address. The `thread_windows_entry_*` rows in
`tests/safety/manifest.d/*.manifest` pin both directions for the Windows target, through
the source and the embedded stdlib, without executing anything:
- the permitted flow, a local of the exact type passed to the adapter inside
  `unsafe`;
- rejected safe calls (direct, through a local alias, a capture, a struct
  field, a global, a generated declaration);
- rejected conversions to an ordinary `(-> i64 i64)` (binding, return,
  parameter, struct field, global, generated declaration), and `cast`, which
  rejects every function type and so is no route either.

Native thread execution on both hosts is covered by the `thread_*` and
`atomic_intrinsics_thread_counter` rows of `tests/integration/native.manifest`,
and semaphore create, wait, post and close by `stdlib/tests/thread_api.tl`.
#7725 owns the common C function pointer representation.

## `stdlib.sync`

| Declaration set | Effect | Reason or safe proof |
| --- | --- | --- |
| `sync-windows-virtual-alloc`, `sync-windows-virtual-free`, `runtime-alloc`, `runtime-free`, `addr->mut-i64`, `addr-slot->mut-i64`, `addr-slot->i64` | unsafe | Allocate/free or reconstruct a raw pointer; callers prove byte extent, eight-byte slot alignment, and ownership. |
| `atomic-i64-load`, `atomic-i64-store!`, `atomic-i64-add!`, `atomic-i64-fetch-add!`, `atomic-i64-cas!`; `atomic-i64-load-ptr`, `atomic-i64-store-ptr!`, `atomic-i64-add-ptr!`, `atomic-i64-fetch-add-ptr!`, `atomic-i64-cas-ptr!`; `read-i64`, `write-i64!` | unsafe | Dereference raw address/slot or pointer. Atomic externs remain seqcst; a raw integer supplies no alignment or live-cell proof. |
| `semaphore`, `semaphore-wait`, `semaphore-post`, `semaphore-close` | unsafe | Reconstruct or operate on a native handle. |
| Mutex cell allocation, registration, lock-grant, holder lookup, grant validation and release, close and token reconstruction | unsafe | The generated module supplies its unique registry family and payload layout. The lock lease spans semaphore wait, exclusive payload access and guard cleanup. Close detaches the resource before releasing native storage. |
| Channel ring allocation and registration, reservation, publication and close | unsafe | The generated module supplies its unique registry family and payload layout. A lease pins the resource across the wait and slot access. Close detaches the resource before disposing of its ring and semaphores. |
| Generated `(sync.channel T)` and `(sync.mutex T)` `store-raw!` and `load-raw` | unsafe | Snapshots transport registry identity. Keep the source authority and snapshot storage live through import. The registry checks the family, rights and live identity before issuing independent authority. |
| Generated mutex `create`, `share`, `lock`, `replace!`, `close` and i64 guard `get`/`set!`/`add!` | safe | Each guard operation checks the holder identity before accessing the slot. A failed lock or invalid guard access aborts with exit 134. |
| Generated channel `create`, `share`, `send`, `recv`, `close` | safe | Each operation validates an opaque authority before reaching the ring. Slot bounds follow from the fixed capacity and lease protocol. Send and receive publish or consume one value at commit. |
| Generated `max-capacity`, `raw-field-count`, and mutex `empty`, `create-initial-ok?`/`create-initial-or` | safe | Pure queries or delegating typed operations. An empty mutex fails validation before touching storage. |
| `abort`, `sync-windows-exit-process`, `test-fail`, `test-assert` | safe | Termination/assertion does not trust a caller-supplied address or handle. |

A successful send transfers the payload. A precommit `SendErr` carries
the unsent payload. A postcommit `SendCommittedPoisoned` has transferred
it and reports that the channel was poisoned. A receive that consumes a
value before poisoning returns it in `RecvCommittedPoisoned`. Close
requires all leases to have finished and revokes every issued authority.
