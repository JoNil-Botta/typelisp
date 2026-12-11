;# stdlib/process_runtime.tl - Process-execution runtime for TypeLisp.
;#
;# Pure-TypeLisp implementations of the `tl_process_output`,
;# `tl_process_inherit`, `tl_process_start`, and `tl_process_wait` runtime
;# helpers that the `tl` API surface calls.
;# These replace the former hand-written backend assembly
;# (`compiler-backend-runtime-process-output-functions` and
;# `compiler-backend-runtime-windows-process-output-functions`): the bodies below
;# issue the same OS calls directly, selecting per-target behavior with
;# `(cfg windows …)`.
;#
;# Linux uses raw syscalls (memfd-captured stdout/stderr, a pipe2 stdin feed or,
;# for plain asynchronous `start`, a rewound memfd stdin, an `execve` failure-marker pipe, vfork/execve, and wait4 exit-status decoding) and
;# supports the asynchronous `start`/`wait` pair. Windows uses kernel32
;# CreateProcessA with temp files for capture and a pipe for supplied stdin.
;# Synchronous and asynchronous Windows calls share the checked lifecycle.
;# `inherit` leaves a child attached to the caller's stdout/stderr streams while
;# still waiting for and returning its exit status.
;#
;# Usage: imported by `tl` (which provides the public wrappers).
(import stdlib.byte_buf)
(import stdlib.byte_buf_core)
(import stdlib.env)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.process_harness as harness)
(import stdlib.time)
(cfg test (import stdlib.test))
(cfg windows (import stdlib.fs))
(cfg windows (import stdlib.thread))
(cfg
  process-linux-test-hooks
  (import tests.integration.process_runtime_linux_hooks as process_linux_test_hooks))

;: Runtime argv sequence. Its authoritative count is the backing-array length.
;: `stdlib.process` validates and converts the public model before invoking an
;: unsafe OS entry; source-level construction alone grants no execution access.
(defstruct ProcessRuntimeStringList
  (slots (__tl_dyn-array String)))

;: Runtime optional string value.
(defstruct ProcessRuntimeMaybeString
  (present bool)
  (value String))

;: Runtime environment override entry.
(defstruct ProcessRuntimeEnvEntry
  (name String)
  (value String)
  (unset? bool))

;: Runtime environment override sequence with an authoritative array length.
(defstruct ProcessRuntimeEnvList
  (slots (__tl_dyn-array ProcessRuntimeEnvEntry)))

;: Runtime mirror of the public command-storage count cap. Safe builders reject
;: growth before arithmetic or allocation; unsafe OS entry points additionally
;: require their caller to have run public command validation.
(define process-runtime-storage-max-count : i64
  4096)

;: Cap pointer-vector layouts that include inherited environment entries and
;: trailing nulls. This is larger than the public override/argv cap but keeps
;: host-derived count arithmetic bounded.
(define process-runtime-layout-max-count : i64
  16384)

;: Cap one materialized `NAME=VALUE` buffer after public per-field validation.
(define process-runtime-cstring-max-bytes : i64
  8388608)

;: Add runtime storage counts without overflow or cap bypass.
(define (process-runtime-checked-count-add [left : i64] [right : i64]) : i64
  (if (or
    (< left 0)
    (< right 0)
    (> left process-runtime-storage-max-count)
    (> right (- process-runtime-storage-max-count left)))
    (io.panic "process: command storage limit exceeded")
    (+ left right)))

;: Add pointer-vector layout counts without overflow or host-size amplification.
(define (process-runtime-checked-layout-add [left : i64] [right : i64]) : i64
  (if (or
    (< left 0)
    (< right 0)
    (> left process-runtime-layout-max-count)
    (> right (- process-runtime-layout-max-count left)))
    (io.panic "process: runtime pointer layout limit exceeded")
    (+ left right)))

;: Add C-string buffer lengths without overflow or oversized allocation.
(define (process-runtime-checked-byte-add [left : i64] [right : i64]) : i64
  (if (or
    (< left 0)
    (< right 0)
    (> left process-runtime-cstring-max-bytes)
    (> right (- process-runtime-cstring-max-bytes left)))
    (io.panic "process: runtime string layout limit exceeded")
    (+ left right)))

;: Runtime optional string view.
(defstruct ProcessRuntimeMaybeStringInfo
  (value String)
  (present bool))

;: Runtime environment policy code: start from the parent environment, drop
;: the names `env` overrides, then append the overrides.
(define process-runtime-env-inherit : i64
  0)

;: Runtime environment policy code: the child environment is exactly the `env`
;: rows. The parent environment is never read.
(define process-runtime-env-exact : i64
  1)

;: Runtime command data consumed only across the validated unsafe OS boundary.
;: `env-policy` is `process-runtime-env-inherit` or `process-runtime-env-exact`;
;: the entry points reject any other value before preparing a spawn.
(defstruct ProcessRuntimeCommand
  (executable String)
  (argv ProcessRuntimeStringList)
  (cwd ProcessRuntimeMaybeString)
  (env ProcessRuntimeEnvList)
  (env-policy i64)
  (stdin ProcessRuntimeMaybeString)
  (inherit-stdout-to-stderr bool)
  (mask-shared-writes bool)
  ;; Sealed launch image descriptor (`-1` executes `executable` by path).
  (exec-image i64))

;: Private captured output data.
(defstruct ProcessRuntimeOutput
  (status i64)
  (stdout String)
  (stderr String))

;: Runtime asynchronous child capability. The boxed scalar is an issued token,
;: not a native PID, descriptor, or HANDLE. Its arena-stable box identity and
;: generation must both match the private registry before a wait can acquire
;: native authority; a structural clone receives a different identity and no
;: authority. The field cleanup consumes still-live children.
(defstruct ProcessRuntimeChild
  (:must-use)
  (:cleanup cleanup-process-runtime-child)
  (authority (Box i64) (:cleanup process-runtime-child-authority-cleanup)))

;: Private structured runtime failures.
(defenum ProcessRuntimeError
  (ProcessRuntimeInvalidCommand String)
  (ProcessRuntimeSpawnFailed String)
  (ProcessRuntimeWaitFailed String)
  (ProcessRuntimeUnsupported String))

;: Private runtime captured-output result.
(defenum ResultProcessRuntimeOutput
  (:must-use)
  (OkProcessRuntimeOutput ProcessRuntimeOutput)
  (ErrProcessRuntimeOutput ProcessRuntimeError))

;: Native observation keeps the process identity claimed and waitable.
(defenum ProcessRuntimeChildObservation
  (:must-use)
  (ProcessRuntimeChildExited)
  (ProcessRuntimeChildRunning)
  (ProcessRuntimeChildObservationFailed String bool))

;: Runtime bounded-wait outcome. Recoverable failures leave the authority in
;: place. Terminal reap or loss of wait authority retires it.
(defenum ResultProcessRuntimeWaitFor
  (:must-use)
  (ProcessRuntimeWaitFinished ResultProcessRuntimeOutput)
  (ProcessRuntimeWaitTimedOut))

;: Private runtime async-start result.
(defenum ResultProcessRuntimeChild
  (:must-use)
  (:cleanup cleanup-result-process-runtime-child)
  (OkProcessRuntimeChild ProcessRuntimeChild (:owned))
  (ErrProcessRuntimeChild ProcessRuntimeError))

;: Single-pass destructured captured-output result for imported callers.
(defstruct ProcessRuntimeOutputInfo
  (:must-use)
  (ok bool)
  (kind i64)
  (status i64)
  (stdout String)
  (stderr String)
  (message String))

;: Single-pass destructured child result for imported callers. Error rows carry
;: an unregistered dummy authority so no native handle ever crosses modules.
(defstruct ProcessRuntimeChildInfo
  (:must-use)
  (ok bool)
  (kind i64)
  (authority (Box i64))
  (message String))

;: Native child resources claimed exactly once from the private registry.
(defstruct ProcessRuntimeChildClaim
  (:must-use)
  (ok bool)
  (pid i64)
  (stdout-handle i64)
  (stderr-handle i64)
  (stdin-context i64 (:opaque))
  (containment i64 (:opaque))
  (pending-drain i64 (:opaque))
  (slot i64 (:opaque))
  (capture-limits-word i64 (:opaque))
  (harness-section i64 (:opaque)))

;: Settlement owns auxiliary native resources. Success leaves only the two
;: captures open. A finished failure has already released those as well.
(defenum ProcessRuntimeContainedSettlement
  (:must-use)
  (ProcessRuntimeContainedSettled i64)
  (ProcessRuntimeContainedSettlementFailed ProcessRuntimeError bool)
  (ProcessRuntimeContainedProtectionFailed
    ProcessCaptureStream
    ProcessCaptureError
    ProcessRuntimeError))

;: Internal result of reserving capacity before any native spawn operation.
(defenum ProcessRuntimeChildReservation
  (:must-use)
  (:cleanup cleanup-process-runtime-child-reservation)
  (ProcessRuntimeChildReserved ProcessRuntimeChild (:owned))
  (ProcessRuntimeChildRegistryExhausted))

;: Move-preserving snapshot of a boxed authority's private identity.
(defstruct ProcessRuntimeChildAuthorityIdentity
  (:must-use)
  (authority (Box i64))
  (address i64)
  (token i64))

;: Fixed maximum number of simultaneously live asynchronous children.
(define process-runtime-child-registry-capacity : i64
  (cfg process-linux-test-hooks 4 4096))

;: Largest generation that keeps the encoded token positive.
(define process-runtime-child-registry-max-generation : i64
  2251799813685246)

;: Allocate one initialized process-lifetime child-registry table.
(unsafe
  (define (process-runtime-child-registry-make-table) : (MutPtr i64)
    (let
      [items : (__tl_dyn-array i64)
        (__tl_make-array i64 process-runtime-child-registry-capacity)]
      (unsafe
        (__tl_array-data items)))))

;: Registry state: 0 free, 1 live, 2 retired, 3 reserved, 4 leased.
(define process-runtime-child-registry-states : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Monotonic per-slot generation counters.
(define process-runtime-child-registry-generations : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Exact arena-stable box address authorized for each live slot.
(define process-runtime-child-registry-authorities : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Native resources retained only behind a live issued authority.
(define process-runtime-child-registry-pids : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Native stdout capture descriptors retained for issued children.
(define process-runtime-child-registry-stdout : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Native stderr capture descriptors retained for issued children.
(define process-runtime-child-registry-stderr : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Packed bounded-capture limits, stored behind the same lease as the files.
(define process-runtime-child-registry-capture : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Windows stdin worker state retained for issued children with input.
(cfg
  windows
  (define process-runtime-child-registry-stdin : (MutPtr i64)
    (unsafe
      (process-runtime-child-registry-make-table))))

;: Owned Windows Job handle or encoded Linux supervisor socket. Zero is direct.
(define process-runtime-child-registry-containment : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Linux retry request or Windows heap-owned member handles, under the lease.
(define process-runtime-child-registry-pending : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: A zero word denotes an absent private harness section.
(define process-runtime-child-registry-harness-sections : (MutPtr i64)
  (unsafe
    (process-runtime-child-registry-make-table)))

;: Slot at which the next bounded registration scan begins.
(define process-runtime-child-registry-next : i64
  0)

;: Process-wide lock protecting child registration and exact-once claiming.
(define process-runtime-child-registry-lock : i64
  0)

;: Read one registry word while holding the registry lock.
(unsafe
  (define (process-runtime-child-registry-ref
    [items : (MutPtr i64)]
    [index : i64]) : i64
    (unsafe
      (ptr-read (ptr-cast (ptr-offset items index) : (Ptr i64))))))

;: Write one registry word while holding the registry lock.
(unsafe
  (define (process-runtime-child-registry-set!
    [items : (MutPtr i64)]
    [index : i64]
    [value : i64]) : unit
    (unsafe
      (ptr-write! (ptr-offset items index) value))))

;: Acquire the process-wide child registry lock.
(unsafe
  (define (process-runtime-child-registry-lock!) : unit
    (let
      [lock : (MutPtr i64)
        (unsafe
          (ptr-addr-of process-runtime-child-registry-lock))]
      (while (!=
        (unsafe
          (atomic-cas! lock 0 1))
        0)
        unit))))

;: Release the process-wide child registry lock.
(unsafe
  (define (process-runtime-child-registry-unlock!) : unit
    (unsafe
      (atomic-store! (ptr-addr-of process-runtime-child-registry-lock) 0))))

;: Read the arena-stable address stored in a Box handle without exposing it to
;: safe callers. Returning the Box preserves its move-only ownership.
(define (process-runtime-child-authority-identity [authority : (Box i64)]) : ProcessRuntimeChildAuthorityIdentity
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of authority) : (Ptr i64))))]
    [token : i64 (deref authority)]
    (ProcessRuntimeChildAuthorityIdentity authority address token)))

;: Find a reusable child slot while holding the registry lock.
(unsafe
  (define (process-runtime-child-registry-find-free [start : i64]) : i64
    (let
      [offset : i64 0]
      [found : i64 -1]
      (while (and
        (< offset process-runtime-child-registry-capacity)
        (< found 0))
        (let
          [slot : i64
            (% (+ start offset) process-runtime-child-registry-capacity)]
          (if (=
            (unsafe
              (process-runtime-child-registry-ref
                process-runtime-child-registry-states
                slot))
            0)
            (set! found slot)
            unit)
          (set! offset (+ offset 1))))
      found)))

;: Reserve a slot and its unique boxed authority before preparing or spawning.
;: State 3 is reserved, state 1 owns native resources, state 2 is retired.
;: Cleanup of a reserved authority frees capacity without any native operation.
(unsafe
  (define (process-runtime-child-reserve) : ProcessRuntimeChildReservation
    (unsafe
      (process-runtime-child-registry-lock!))
    (let
      [slot : i64
        (unsafe
          (process-runtime-child-registry-find-free
            process-runtime-child-registry-next))]
      (if (< slot 0)
        (begin
          (unsafe
            (process-runtime-child-registry-unlock!))
          (ProcessRuntimeChildRegistryExhausted))
        (let
          [previous : i64
            (unsafe
              (process-runtime-child-registry-ref
                process-runtime-child-registry-generations
                slot))]
          [generation : i64 (+ previous 1)]
          (if (> generation process-runtime-child-registry-max-generation)
            (begin
              (unsafe
                (process-runtime-child-registry-set!
                  process-runtime-child-registry-states
                  slot
                  2))
              (unsafe
                (process-runtime-child-registry-unlock!))
              (unsafe
                (process-runtime-child-reserve)))
            (let
              [token : i64
                (+ (* generation process-runtime-child-registry-capacity) slot)]
              [identity : ProcessRuntimeChildAuthorityIdentity
                (process-runtime-child-authority-identity (box token))]
              (unsafe
                (process-runtime-child-registry-set!
                  process-runtime-child-registry-generations
                  slot
                  generation))
              (unsafe
                (process-runtime-child-registry-set!
                  process-runtime-child-registry-authorities
                  slot
                  identity.address))
              (unsafe
                (process-runtime-child-registry-set!
                  process-runtime-child-registry-pids
                  slot
                  -1))
              (unsafe
                (process-runtime-child-registry-set!
                  process-runtime-child-registry-stdout
                  slot
                  -1))
              (unsafe
                (process-runtime-child-registry-set!
                  process-runtime-child-registry-stderr
                  slot
                  -1))
              (unsafe
                (process-runtime-child-registry-set!
                  process-runtime-child-registry-states
                  slot
                  3))
              (set!
                process-runtime-child-registry-next
                (% (+ slot 1) process-runtime-child-registry-capacity))
              (unsafe
                (process-runtime-child-registry-unlock!))
              (ProcessRuntimeChildReserved
                (ProcessRuntimeChild identity.authority)))))))))

;: Clear an owned registry slot under the registry lock.
(unsafe
  (define (process-runtime-child-registry-clear! [slot : i64]) : unit
    (unsafe
      (process-runtime-child-registry-set!
        process-runtime-child-registry-states
        slot
        0)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-authorities
        slot
        0)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-pids
        slot
        -1)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-stdout
        slot
        -1)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-stderr
        slot
        -1)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-capture
        slot
        0)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-containment
        slot
        0)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-pending
        slot
        0)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-harness-sections
        slot
        0)
      (cfg
        windows
        (process-runtime-child-registry-set!
          process-runtime-child-registry-stdin
          slot
          0)
        unit))))

;: Acquire a live slot by its generation and box identity. A lease retains the
;: slot until the caller restores or retires it. No OS call holds the lock.
(unsafe
  (define (process-runtime-child-acquire
    [token : i64]
    [address : i64]
    [lease? : bool]) : ProcessRuntimeChildClaim
    (let
      [claim : ProcessRuntimeChildClaim
        (ProcessRuntimeChildClaim false -1 -1 -1 0 0 0 -1 0 -1)]
      (when (<= token 0) (return claim))
      (unsafe
        (process-runtime-child-registry-lock!)
        (let
          [slot : i64 (% token process-runtime-child-registry-capacity)]
          [generation : i64 (/ token process-runtime-child-registry-capacity)]
          [state : i64
            (process-runtime-child-registry-ref
              process-runtime-child-registry-states
              slot)]
          (when
            (and
              (> generation 0)
              (=
                generation
                (process-runtime-child-registry-ref
                  process-runtime-child-registry-generations
                  slot))
              (=
                address
                (process-runtime-child-registry-ref
                  process-runtime-child-registry-authorities
                  slot)))
            (when
              (= state 1)
              (set!
                claim
                (ProcessRuntimeChildClaim
                  true
                  (process-runtime-child-registry-ref
                    process-runtime-child-registry-pids
                    slot)
                  (process-runtime-child-registry-ref
                    process-runtime-child-registry-stdout
                    slot)
                  (process-runtime-child-registry-ref
                    process-runtime-child-registry-stderr
                    slot)
                  (cfg
                    windows
                    (process-runtime-child-registry-ref
                      process-runtime-child-registry-stdin
                      slot)
                    0)
                  (process-runtime-child-registry-ref
                    process-runtime-child-registry-containment
                    slot)
                  (process-runtime-child-registry-ref
                    process-runtime-child-registry-pending
                    slot)
                  slot
                  (process-runtime-child-registry-ref
                    process-runtime-child-registry-capture
                    slot)
                  (-
                    (process-runtime-child-registry-ref
                      process-runtime-child-registry-harness-sections
                      slot)
                    1))))
            (cond
              [(and lease? (= state 1))
                (process-runtime-child-registry-set!
                  process-runtime-child-registry-states
                  slot
                  4)]
              [(and (not lease?) (or (= state 1) (= state 3)))
                (process-runtime-child-registry-clear! slot)]
              [else unit])))
        (process-runtime-child-registry-unlock!))
      claim)))

;: Atomically consume an authority and detach its resources, or release a
;: reservation that never acquired native resources.
(unsafe
  (define (process-runtime-child-claim [authority : (Box i64)]) : ProcessRuntimeChildClaim
    (let
      [identity : ProcessRuntimeChildAuthorityIdentity
        (process-runtime-child-authority-identity authority)]
      (unsafe
        (process-runtime-child-acquire identity.token identity.address false)))))

;: Borrow the issued box in place so a recoverable error leaves it usable.
(unsafe
  (define (process-runtime-child-lease [authority : (&mut (Box i64))]) : ProcessRuntimeChildClaim
    (let
      [identity : ProcessRuntimeChildAuthorityIdentity
        (process-runtime-child-authority-identity
          (replace! (deref authority) (box 0)))]
      (set! (deref authority) identity.authority)
      (unsafe
        (process-runtime-child-acquire identity.token identity.address true)))))

;: Return exclusive access to the original owner, or invalidate its token
;: after native finalization.
(unsafe
  (define (process-runtime-child-release
    [claim : (& ProcessRuntimeChildClaim)]
    [authority : (&mut (Box i64))]
    [finished? : bool]) : unit
    (unsafe
      (process-runtime-child-registry-lock!)
      (if finished?
        (begin
          (set! (deref (deref authority)) 0)
          (process-runtime-child-registry-clear! claim.slot))
        (begin
          (process-runtime-child-registry-set!
            process-runtime-child-registry-pending
            claim.slot
            claim.pending-drain)
          (process-runtime-child-registry-set!
            process-runtime-child-registry-states
            claim.slot
            1)))
      (process-runtime-child-registry-unlock!))))

;: Return an empty runtime argv list.
(define (args-empty) : ProcessRuntimeStringList
  (ProcessRuntimeStringList (__tl_make-array String 0)))

;: Prepend an owned argv string, copying `rest` into a right-sized array.
(define (args-cons [value : String] [rest : ProcessRuntimeStringList]) : ProcessRuntimeStringList
  (let
    [len : i64 (array-length rest.slots)]
    [next : i64 (process-runtime-checked-count-add len 1)]
    [slots : (__tl_dyn-array String) (__tl_make-array String next)]
    [index : i64 0]
    (set! (array-ref slots 0) value)
    (while (< index len)
      (set!
        (array-ref slots (+ index 1))
        (string.copy (& (array-ref rest.slots index))))
      (set! index (+ index 1)))
    (ProcessRuntimeStringList slots)))

;: Return an empty runtime environment override list.
(define (env-empty) : ProcessRuntimeEnvList
  (ProcessRuntimeEnvList (__tl_make-array ProcessRuntimeEnvEntry 0)))

;: Prepend an owned environment override, copying `rest` into a right-sized
;: array.
(define (env-entry-cons
  [head : ProcessRuntimeEnvEntry]
  [rest : ProcessRuntimeEnvList]) : ProcessRuntimeEnvList
  (let
    [len : i64 (array-length rest.slots)]
    [next : i64 (process-runtime-checked-count-add len 1)]
    [slots : (__tl_dyn-array ProcessRuntimeEnvEntry)
      (__tl_make-array ProcessRuntimeEnvEntry next)]
    [index : i64 0]
    (set! (array-ref slots 0) head)
    (while (< index len)
      (let
        [entry : (& rest ProcessRuntimeEnvEntry)
          (& (array-ref rest.slots index))]
        (set!
          (array-ref slots (+ index 1))
          (ProcessRuntimeEnvEntry
            (string.copy (& entry.name))
            (string.copy (& entry.value))
            entry.unset?)))
      (set! index (+ index 1)))
    (ProcessRuntimeEnvList slots)))

;: Prepend an explicit environment value, including an empty string.
(define (env-cons
  [name : String]
  [value : String]
  [rest : ProcessRuntimeEnvList]) : ProcessRuntimeEnvList
  (env-entry-cons (ProcessRuntimeEnvEntry name value false) rest))

;: Prepend an inherited name to remove without emitting an override value.
(define (env-unset-cons [name : String] [rest : ProcessRuntimeEnvList]) : ProcessRuntimeEnvList
  (env-entry-cons (ProcessRuntimeEnvEntry name "" true) rest))

;: Return a missing runtime optional string.
(define (no-string) : ProcessRuntimeMaybeString
  (ProcessRuntimeMaybeString false ""))

;: Return a present runtime optional string.
(define (some-string [value : String]) : ProcessRuntimeMaybeString
  (ProcessRuntimeMaybeString true value))

;: Construct a private runtime command whose `env` rows override the
;: inherited environment.
(define (command-full
  [executable : String]
  [argv : ProcessRuntimeStringList]
  [cwd : ProcessRuntimeMaybeString]
  [env : ProcessRuntimeEnvList]
  [stdin : ProcessRuntimeMaybeString]) : ProcessRuntimeCommand
  (ProcessRuntimeCommand
    executable
    argv
    cwd
    env
    process-runtime-env-inherit
    stdin
    false
    false
    -1))

;: Construct a private runtime command with an explicit environment policy
;: code (`process-runtime-env-inherit` or `process-runtime-env-exact`).
(define (command-full-with-env-policy
  [executable : String]
  [argv : ProcessRuntimeStringList]
  [cwd : ProcessRuntimeMaybeString]
  [env : ProcessRuntimeEnvList]
  [env-policy : i64]
  [stdin : ProcessRuntimeMaybeString]) : ProcessRuntimeCommand
  (ProcessRuntimeCommand
    executable
    argv
    cwd
    env
    env-policy
    stdin
    false
    false
    -1))

;: Return the number of runtime argv entries.
(define (args-count [args : (& args ProcessRuntimeStringList)]) : i64
  (array-length args.slots))

;: Return a destructured optional string.
(define (maybe-string-info [value : ProcessRuntimeMaybeString]) : ProcessRuntimeMaybeStringInfo
  (ProcessRuntimeMaybeStringInfo value.value value.present))

;: Return whether a destructured optional string is present.
(define (maybe-string-info-present?
  [info : (& info ProcessRuntimeMaybeStringInfo)]) : bool
  info.present)

;: Return the borrowed string from a destructured optional string.
(define (maybe-string-info-value
  [info : (& info ProcessRuntimeMaybeStringInfo)]) : (& info str)
  (& info.value))

;: Return the borrowed executable path from a runtime command.
(define (command-executable [command : (& command ProcessRuntimeCommand)]) : (&
    command
    str)
  (& command.executable))

;: Return the borrowed argv list from a runtime command.
(define (command-argv [command : (& command ProcessRuntimeCommand)]) : (&
    command
    ProcessRuntimeStringList)
  (& command.argv))

;: Return the borrowed cwd setting from a runtime command.
(define (command-cwd [command : (& command ProcessRuntimeCommand)]) : (&
    command
    ProcessRuntimeMaybeString)
  (& command.cwd))

;: Return the borrowed environment override list from a runtime command.
(define (command-env [command : (& command ProcessRuntimeCommand)]) : (&
    command
    ProcessRuntimeEnvList)
  (& command.env))

;: Return the environment policy code from a runtime command.
(define (command-env-policy [command : (& command ProcessRuntimeCommand)]) : i64
  command.env-policy)

;: Return true when a runtime command's environment policy code is one of the
;: two defined policies.
(define (command-env-policy-known?
  [command : (& command ProcessRuntimeCommand)]) : bool
  (or
    (= command.env-policy process-runtime-env-inherit)
    (= command.env-policy process-runtime-env-exact)))

;: The error every entry point returns for an unknown environment policy code,
;: before any OS action and without falling back to inheritance.
(define (env-policy-error) : ProcessRuntimeError
  (ProcessRuntimeInvalidCommand "process: unsupported environment policy"))

;: Return the borrowed stdin setting from a runtime command.
(define (command-stdin [command : (& command ProcessRuntimeCommand)]) : (&
    command
    ProcessRuntimeMaybeString)
  (& command.stdin))

;: Construct a successful captured-output runtime result.
(define (output-ok [status : i64] [stdout : String] [stderr : String]) : ResultProcessRuntimeOutput
  (OkProcessRuntimeOutput (ProcessRuntimeOutput status stdout stderr)))

;: Publish native resources into the caller-owned reserved authority. The caller
;: must hold the unique reservation across prepare/exec; it cannot be exhausted
;: or claimed by another start. No registry lock crosses a native operation.
(unsafe
  (define (child-ok
    [reservation : (&mut reservation ProcessRuntimeChild)]
    [pid : i64]
    [stdout-handle : i64]
    [stderr-handle : i64]
    ;; lint-allow: unused-variable -- Windows-only stdin worker state
    [stdin-context : i64]
    [containment : i64]
    [harness-section : i64]) : ResultProcessRuntimeChild
    (unsafe
      (let
        [identity : ProcessRuntimeChildAuthorityIdentity
          (process-runtime-child-authority-identity
            (replace! reservation.authority (box 0)))]
        [slot : i64 (% identity.token process-runtime-child-registry-capacity)]
        (begin
          (process-runtime-child-registry-lock!)
          (process-runtime-child-registry-set!
            process-runtime-child-registry-pids
            slot
            pid)
          (process-runtime-child-registry-set!
            process-runtime-child-registry-stdout
            slot
            stdout-handle)
          (process-runtime-child-registry-set!
            process-runtime-child-registry-stderr
            slot
            stderr-handle)
          (process-runtime-child-registry-set!
            process-runtime-child-registry-containment
            slot
            containment)
          (cfg
            windows
            (process-runtime-child-registry-set!
              process-runtime-child-registry-stdin
              slot
              stdin-context)
            unit)
          (process-runtime-child-registry-set!
            process-runtime-child-registry-harness-sections
            slot
            (+ harness-section 1))
          (process-runtime-child-registry-set!
            process-runtime-child-registry-states
            slot
            1)
          (process-runtime-child-registry-unlock!)
          (cfg
            process-linux-test-hooks
            (process_linux_test_hooks.record-child!
              pid
              stdout-handle
              stderr-handle)
            unit)
          (OkProcessRuntimeChild (ProcessRuntimeChild identity.authority)))))))

;: Construct a runtime output error result.
(define (output-error [error : ProcessRuntimeError]) : ResultProcessRuntimeOutput
  (ErrProcessRuntimeOutput error))

;: Construct a runtime child error result.
(define (child-error [error : ProcessRuntimeError]) : ResultProcessRuntimeChild
  (ErrProcessRuntimeChild error))

;: Construct a spawn-failure runtime output result.
(define (output-spawn-failed [message : String]) : ResultProcessRuntimeOutput
  (ErrProcessRuntimeOutput (ProcessRuntimeSpawnFailed message)))

;: Construct a wait-failure runtime output result.
(define (output-wait-failed [message : String]) : ResultProcessRuntimeOutput
  (ErrProcessRuntimeOutput (ProcessRuntimeWaitFailed message)))

;: Construct an unsupported runtime output result.
(define (output-unsupported [message : String]) : ResultProcessRuntimeOutput
  (ErrProcessRuntimeOutput (ProcessRuntimeUnsupported message)))

;: Construct a spawn-failure runtime child result.
(define (child-spawn-failed [message : String]) : ResultProcessRuntimeChild
  (ErrProcessRuntimeChild (ProcessRuntimeSpawnFailed message)))

;: Construct a wait-failure runtime child result.
(define (child-wait-failed [message : String]) : ResultProcessRuntimeChild
  (ErrProcessRuntimeChild (ProcessRuntimeWaitFailed message)))

;: Construct an unsupported runtime child result.
(define (child-unsupported [message : String]) : ResultProcessRuntimeChild
  (ErrProcessRuntimeChild (ProcessRuntimeUnsupported message)))

;: Return true when a runtime output result is an `Ok`.
(define (result-output-ok? [result : ResultProcessRuntimeOutput]) : bool
  (match result
    [(OkProcessRuntimeOutput _) true]
    [(ErrProcessRuntimeOutput _) false]))

;: Return captured status, or `fallback` when `result` is an error.
(define (result-status-or
  [result : ResultProcessRuntimeOutput]
  [fallback : i64]) : i64
  (match result
    [(OkProcessRuntimeOutput output) output.status]
    [(ErrProcessRuntimeOutput _) fallback]))

;: Return an error kind code, or `fallback` when `result` is ok.
(define (result-error-kind-or
  [result : ResultProcessRuntimeOutput]
  [fallback : i64]) : i64
  (match result
    [(OkProcessRuntimeOutput _) fallback]
    [(ErrProcessRuntimeOutput error)
      (match error
        [(ProcessRuntimeInvalidCommand _) 0]
        [(ProcessRuntimeSpawnFailed _) 1]
        [(ProcessRuntimeWaitFailed _) 2]
        [(ProcessRuntimeUnsupported _) 3])]))

;: Return an error message, or `fallback` when `result` is ok.
(define (result-error-message-or
  [result : ResultProcessRuntimeOutput]
  [fallback : String]) : String
  (match result
    [(OkProcessRuntimeOutput _) fallback]
    [(ErrProcessRuntimeOutput error)
      (match error
        [(ProcessRuntimeInvalidCommand message) message]
        [(ProcessRuntimeSpawnFailed message) message]
        [(ProcessRuntimeWaitFailed message) message]
        [(ProcessRuntimeUnsupported message) message])]))

;: Destructure a runtime captured-output result in one pass.
(define (result-output-info [result : ResultProcessRuntimeOutput]) : ProcessRuntimeOutputInfo
  (match result
    [(OkProcessRuntimeOutput output)
      (ProcessRuntimeOutputInfo
        true
        0
        output.status
        output.stdout
        output.stderr
        "")]
    [(ErrProcessRuntimeOutput error)
      (match error
        [(ProcessRuntimeInvalidCommand message)
          (ProcessRuntimeOutputInfo false 0 (- 0 1) "" "" message)]
        [(ProcessRuntimeSpawnFailed message)
          (ProcessRuntimeOutputInfo false 1 (- 0 1) "" "" message)]
        [(ProcessRuntimeWaitFailed message)
          (ProcessRuntimeOutputInfo false 2 (- 0 1) "" "" message)]
        [(ProcessRuntimeUnsupported message)
          (ProcessRuntimeOutputInfo false 3 (- 0 1) "" "" message)])]))

;: Return true when a runtime child result is an `Ok`.
(define (result-child-ok? [result : (& result ResultProcessRuntimeChild)]) : bool
  (match result
    [(OkProcessRuntimeChild _) true]
    [(ErrProcessRuntimeChild _) false]))

;: Return a child-result error kind code, or `fallback` when `result` is ok.
(define (child-result-error-kind-or
  [result : (& result ResultProcessRuntimeChild)]
  [fallback : i64]) : i64
  (match result
    [(OkProcessRuntimeChild _) fallback]
    [(ErrProcessRuntimeChild error)
      (match error
        [(ProcessRuntimeInvalidCommand _) 0]
        [(ProcessRuntimeSpawnFailed _) 1]
        [(ProcessRuntimeWaitFailed _) 2]
        [(ProcessRuntimeUnsupported _) 3])]))

;: Return a child-result error message, or `fallback` when `result` is ok.
(define (child-result-error-message-or
  [result : (& result ResultProcessRuntimeChild)]
  [fallback : String]) : String
  (match result
    [(OkProcessRuntimeChild _) fallback]
    [(ErrProcessRuntimeChild error)
      (match error
        [(ProcessRuntimeInvalidCommand message) (string.copy message)]
        [(ProcessRuntimeSpawnFailed message) (string.copy message)]
        [(ProcessRuntimeWaitFailed message) (string.copy message)]
        [(ProcessRuntimeUnsupported message) (string.copy message)])]))

;: Destructure a runtime child result in one pass.
(define (result-child-info [result : ResultProcessRuntimeChild]) : ProcessRuntimeChildInfo
  (match result
    [(OkProcessRuntimeChild owned)
      ;; The authority moves on; the emptied child owns a token no claim
      ;; accepts, so its cleanup is a no-op.
      (let
        [child : ProcessRuntimeChild owned]
        [authority : (Box i64) (replace! child.authority (box 0))]
        (cleanup-process-runtime-child child)
        (ProcessRuntimeChildInfo true 0 authority ""))]
    [(ErrProcessRuntimeChild error)
      (match error
        [(ProcessRuntimeInvalidCommand message)
          (ProcessRuntimeChildInfo false 0 (box 0) message)]
        [(ProcessRuntimeSpawnFailed message)
          (ProcessRuntimeChildInfo false 1 (box 0) message)]
        [(ProcessRuntimeWaitFailed message)
          (ProcessRuntimeChildInfo false 2 (box 0) message)]
        [(ProcessRuntimeUnsupported message)
          (ProcessRuntimeChildInfo false 3 (box 0) message)])]))

(import stdlib.str_cat)

;; `stdlib.process_borrowed` still resolves legacy unqualified string inspection
;; helpers through this compatibility import.
;; lint-allow: unused-import
(import stdlib.string)

;: Linux inherited environment array (NUL-terminated `char**`). On the freestanding
;: Linux entry the kernel lays out `argc`, `argv[0..]`, a NULL, then `envp[0..]`
;: on the initial stack, so `envp` is `&argv[argc + 1]`. Computed from the
;: `program-argv`/`program-argc` builtins (no new backend symbol — keeps the
;: seed bootstrap working).
(define (linux-envp) : (Ptr (Ptr u8))
  (unsafe
    (env.linux-environ)))

;: Windows kernel32 bindings used by the captured-output path. Referenced only
;: from the Windows branch.
(cfg
  windows
  (unsafe
    (extern (win-get-environment-strings) : (Ptr u8) (:symbol "GetEnvironmentStringsA"))))

(cfg
  windows
  (unsafe
    (extern (win-free-environment-strings [block : (Ptr u8)]) : i32 (:symbol "FreeEnvironmentStringsA"))))

(cfg
  windows
  (unsafe
    (extern (win-get-last-error) : i32 (:symbol "GetLastError"))))

(cfg
  windows
  (unsafe
    (extern (win-create-pipe
      [read-end : (MutPtr i64)]
      [write-end : (MutPtr i64)]
      [security : i64]
      [size : i32]) : i32 (:symbol "CreatePipe"))))

(cfg
  windows
  (unsafe
    (extern (win-set-named-pipe-handle-state
      [handle : i64]
      [mode : (MutPtr i32)]
      [collection : i64]
      [timeout : i64]) : i32 (:symbol "SetNamedPipeHandleState"))))

(cfg
  windows
  (unsafe
    (extern (win-set-handle-information
      [handle : i64]
      [mask : i32]
      [flags : i32]) : i32 (:symbol "SetHandleInformation"))))

(cfg
  windows
  (unsafe
    (extern (win-terminate-process [handle : i64] [status : i32]) : i32 (:symbol "TerminateProcess"))))

(cfg
  windows
  (unsafe
    (extern (win-get-temp-path [arg0 : i32] [arg1 : (MutPtr u8)]) : i32 (:symbol "GetTempPathA"))))

(cfg
  windows
  (unsafe
    (extern (win-create-process
      [arg0 : i64]
      [arg1 : i64]
      [arg2 : i64]
      [arg3 : i64]
      [arg4 : i32]
      [arg5 : i32]
      [arg6 : i64]
      [arg7 : i64]
      [arg8 : i64]
      [arg9 : i64]) : i32 (:symbol "CreateProcessA"))))

(cfg
  windows
  (unsafe
    (extern (win-init-attribute-list
      [list : i64]
      [count : i32]
      [flags : i32]
      [size : (MutPtr u64)]) : i32 (:symbol "InitializeProcThreadAttributeList"))))

(cfg
  windows
  (unsafe
    (extern (win-update-attribute
      [list : i64]
      [flags : i32]
      [attribute : i64]
      [value : i64]
      [size : i64]
      [previous : i64]
      [returned-size : i64]) : i32 (:symbol "UpdateProcThreadAttribute"))))

(cfg
  windows
  (unsafe
    (extern (win-delete-attribute-list [list : i64]) : unit (:symbol "DeleteProcThreadAttributeList"))))

(cfg
  windows
  (unsafe
    (extern (win-wait-single [arg0 : i64] [arg1 : i32]) : i32 (:symbol "WaitForSingleObject"))))

(cfg
  windows
  (unsafe
    (extern (win-get-exit-code [arg0 : i64] [arg1 : (MutPtr i32)]) : i32 (:symbol "GetExitCodeProcess"))))

(cfg
  windows
  (define (windows-exit-dword->status [code : i32]) : i64
    ;; Windows exit codes are unsigned DWORDs. Zero-extension preserves the
    ;; full range, including high-bit NTSTATUS values such as 0xC0000005.
    (bit-and (cast code : i64) 4294967295)))

(cfg
  windows
  (unsafe
    (extern (win-create-file
      [arg0 : (Ptr u8)]
      [arg1 : i64]
      [arg2 : i64]
      [arg3 : i64]
      [arg4 : i64]
      [arg5 : i64]
      [arg6 : i64]) : i64 (:symbol "CreateFileA"))))

(cfg
  windows
  (unsafe
    (extern (win-read-file
      [arg0 : i64]
      [arg1 : (MutPtr u8)]
      [arg2 : i32]
      [arg3 : (MutPtr i32)]
      [arg4 : i64]) : i32 (:symbol "ReadFile"))))

(cfg
  windows
  (unsafe
    (extern (win-set-file-pointer-ex
      [arg0 : i64]
      [arg1 : i64]
      [arg2 : (MutPtr i64)]
      [arg3 : i32]) : i32 (:symbol "SetFilePointerEx"))))

(cfg
  windows
  (unsafe
    (extern (win-close-handle [arg0 : i64]) : i32 (:symbol "CloseHandle"))))

(cfg
  windows
  (unsafe
    (extern (win-get-std-handle [arg0 : i32]) : i64 (:symbol "GetStdHandle"))))

(cfg
  windows
  (unsafe
    (extern (win-get-current-process) : i64 (:symbol "GetCurrentProcess"))))

(cfg
  windows
  (unsafe
    (extern (win-duplicate-handle
      [source-process : i64]
      [source-handle : i64]
      [target-process : i64]
      [target-handle : (MutPtr i64)]
      [desired-access : i64]
      [inherit-handle : i32]
      [options : i32]) : i32 (:symbol "DuplicateHandle"))))

;: Shared spawn-failure result for the captured-output path.
(define (spawn-error) : ResultProcessRuntimeOutput
  (stdlib.process_runtime.output-spawn-failed "process: spawn failed"))

;: Shared wait-failure result for the captured-output path.
(define (wait-error) : ResultProcessRuntimeOutput
  (stdlib.process_runtime.output-wait-failed "process: wait failed"))

;: Shared spawn-failure result for the asynchronous start path.
(define (spawn-error-child) : ResultProcessRuntimeChild
  (stdlib.process_runtime.child-spawn-failed "process: spawn failed"))

;: Shared wait-failure result for the asynchronous start path.
(define (wait-error-child) : ResultProcessRuntimeChild
  (stdlib.process_runtime.child-wait-failed "process: wait failed"))

;: Return the integer address of private byte storage.
(define (array-u8-addr [buf : (& buf (__tl_dyn-array u8))]) : i64
  (unsafe
    (cast (ptr->int (ptr-cast (__tl_array-data (deref buf)) : (Ptr u8))) : i64)))

;: Return the integer address of a byte-builder snapshot backing buffer.
(cfg
  windows
  (define (byte-builder-addr [buf : byte_buf_core.ByteBufBuilder]) : i64
    (let
      [bytes : (__tl_dyn-array u8)
        (byte_buf_core.byte-buf-builder-finish-array (& buf))]
      (stdlib.process_runtime.array-u8-addr (& bytes)))))

;: Return the integer address of private `u64` storage.
(define (array-u64-addr [buf : (& buf (__tl_dyn-array u64))]) : i64
  (unsafe
    (cast (ptr->int (ptr-cast (__tl_array-data (deref buf)) : (Ptr u8))) : i64)))

;: Return the integer address of private `i32` storage.
(define (array-i32-addr [buf : (& buf (__tl_dyn-array i32))]) : i64
  (unsafe
    (cast (ptr->int (ptr-cast (__tl_array-data (deref buf)) : (Ptr u8))) : i64)))

;: Read the unsigned byte at `index` of a C string as an i64.
(unsafe
  (define (byte-at [ptr : (Ptr u8)] [index : i64]) : i64
    (cast
      (unsafe
        (ptr-read (ptr-offset ptr index)))
      : i64)))

;: Convert an integer address into a read-only byte pointer.
(define (addr->ptr [addr : i64]) : (Ptr u8)
  (unsafe
    (int->ptr (cast addr : u64) : (Ptr u8))))

;: Return true when inherited entry `entry` and override entry `override` (both
;: `NAME=VALUE` C strings) share the same NAME (compared up to the override `=`).
;: `fold-case?` selects Windows matching, which compares names after
;: `env-name-fold-byte`; Linux names match byte-exactly.
(unsafe
  (define (cstr-name-matches?
    [entry : (Ptr u8)]
    [override : (Ptr u8)]
    [fold-case? : bool]) : bool
    (unsafe
      (let
        [i : i64 0]
        [matched : bool false]
        [decided : bool false]
        (while (not decided)
          (let
            [oc : i64 (stdlib.process_runtime.byte-at override i)]
            [ec : i64 (stdlib.process_runtime.byte-at entry i)]
            (if (= oc 61)
              (begin
                (set! matched (= ec 61))
                (set! decided true))
              (if (if fold-case?
                (= (env-name-fold-byte ec) (env-name-fold-byte oc))
                (= ec oc))
                (set! i (+ i 1))
                (begin
                  (set! matched false)
                  (set! decided true))))))
        matched))))

;: Return true when inherited entry `entry` is overridden by any address in `ov`
;: (private storage of override `NAME=VALUE` C string addresses). `fold-case?`
;: is the host's name matching, as for `cstr-name-matches?`.
(unsafe
  (define (inherited-overridden?
    [entry : (Ptr u8)]
    [ov : (& ov (__tl_dyn-array u64))]
    [fold-case? : bool]) : bool
    (let
      [n : i64 (array-length ov)]
      [i : i64 0]
      [found : bool false]
      (while (and (not found) (< i n))
        (if (unsafe
          (stdlib.process_runtime.cstr-name-matches?
            entry
            (stdlib.process_runtime.addr->ptr (cast (array-ref ov i) : i64))
            fold-case?))
          (set! found true)
          (set! i (+ i 1))))
      found)))

;; Inherit-policy filtering of one parent entry against the override
;; `GIT_DIR=.git`: the child block keeps the parent entry unless it is
;; overridden, then appends the override. Windows matching leaves exactly one
;; `GIT_DIR` spelling for a case variant; Linux matching keeps both.
(test
  inherited-env-override-name-case
  (unsafe
    (let
      [override : (__tl_dyn-array u8) (env-cstring "GIT_DIR" ".git")]
      [ov : (__tl_dyn-array u64) (__tl_make-array u64 1)]
      [variant : (__tl_dyn-array u8) (io.c-string "git_dir=/app/.git")]
      [same : (__tl_dyn-array u8) (io.c-string "GIT_DIR=/old")]
      [longer : (__tl_dyn-array u8) (io.c-string "git_dirs=/x")]
      [shorter : (__tl_dyn-array u8) (io.c-string "GIT_DI=/x")]
      [bracket : (__tl_dyn-array u8) (io.c-string "A[=1")]
      [brace : (__tl_dyn-array u8) (io.c-string "a{=2")]
      [variant-ptr : (Ptr u8) (addr->ptr (array-u8-addr (& variant)))]
      (set! (array-ref ov 0) (cast (array-u8-addr (& override)) : u64))
      (test.assert-i64-eq
        (+
          (if (inherited-overridden? variant-ptr (& ov) true)
            0
            1)
          1)
        1
        "windows block holds one GIT_DIR spelling")
      (test.assert-i64-eq
        (+
          (if (inherited-overridden? variant-ptr (& ov) false)
            0
            1)
          1)
        2
        "linux block holds both GIT_DIR spellings")
      (test.assert-true
        (and
          (inherited-overridden?
            (addr->ptr (array-u8-addr (& same)))
            (& ov)
            true)
          (inherited-overridden?
            (addr->ptr (array-u8-addr (& same)))
            (& ov)
            false))
        "identical name matches on both hosts")
      (test.assert-true
        (not
          (or
            (inherited-overridden?
              (addr->ptr (array-u8-addr (& longer)))
              (& ov)
              true)
            (inherited-overridden?
              (addr->ptr (array-u8-addr (& shorter)))
              (& ov)
              true)))
        "longer and shorter names never match")
      (test.assert-true
        (not
          (cstr-name-matches?
            (addr->ptr (array-u8-addr (& bracket)))
            (addr->ptr (array-u8-addr (& brace)))
            true))
        "only ASCII letters fold"))))

;: Build a NUL-terminated `NAME=VALUE` C string for an env override.
(unsafe
  (define (env-cstring [name : (& name str)] [value : (& value str)]) : (__tl_dyn-array
      u8)
    (let
      [nl : i64 (string-length name)]
      [vl : i64 (string-length value)]
      [payload : i64 (process-runtime-checked-byte-add nl vl)]
      [capacity : i64 (process-runtime-checked-byte-add payload 2)]
      [buf : byte_buf_core.ByteBufBuilder
        (byte_buf_core.byte-buf-builder-with-capacity capacity)]
      [i : i64 0]
      (while (< i nl)
        (byte_buf_core.byte-buf-builder-push
          (&mut buf)
          (cast (string-ref name i) : u8))
        (set! i (+ i 1)))
      (byte_buf_core.byte-buf-builder-push (&mut buf) (cast 61 : u8))
      (set! i 0)
      (while (< i vl)
        (byte_buf_core.byte-buf-builder-push
          (&mut buf)
          (cast (string-ref value i) : u8))
        (set! i (+ i 1)))
      (byte_buf_core.byte-buf-builder-push (&mut buf) (cast 0 : u8))
      (byte_buf_core.byte-buf-builder-finish-array (& buf)))))

;: Materialize the override list into an array of `NAME=VALUE` C string
;: addresses.
(unsafe
  (define (build-override-cstrings [env : (& env ProcessRuntimeEnvList)]) : (__tl_dyn-array
      u64)
    (let
      [count : i64 (array-length env.slots)]
      [ov : (__tl_dyn-array u64) (__tl_make-array u64 count)]
      [index : i64 0]
      (while (< index count)
        (let
          [entry : (& env ProcessRuntimeEnvEntry)
            (& (array-ref env.slots index))]
          (set!
            (array-ref ov index)
            (unsafe
              (cast
                (ptr->int
                  (io.array-const-ptr
                    (stdlib.process_runtime.env-cstring
                      (& entry.name)
                      (& entry.value))))
                : u64)))
          (set! index (+ index 1))))
      ov)))

;: A name byte folded for Windows environment-name comparison: ASCII
;: lowercase letters become uppercase, every other byte is itself. No locale or
;: code page is consulted.
(define (env-name-fold-byte [byte : i64]) : i64
  (if (and (>= byte 97) (<= byte 122))
    (- byte 32)
    byte))

;: Compare two environment variable names the way a Windows environment block
;: orders them: bytewise after `env-name-fold-byte`, a proper prefix first.
;: Returns a negative, zero or positive i64. Zero means Windows treats the two
;: names as the same variable.
(define (env-name-fold-compare [left : (& left str)] [right : (& right str)]) : i64
  (let
    [left-len : i64 (string-length left)]
    [right-len : i64 (string-length right)]
    [n : i64
      (if (< left-len right-len)
        left-len
        right-len)]
    [index : i64 0]
    [result : i64 0]
    (while (and (= result 0) (< index n))
      (set!
        result
        (-
          (env-name-fold-byte (cast (string-ref left index) : i64))
          (env-name-fold-byte (cast (string-ref right index) : i64))))
      (set! index (+ index 1)))
    (if (= result 0)
      (- left-len right-len)
      result)))

;: The row indices of `env` in Windows environment-block order: ascending by
;: `env-name-fold-compare`, equal names in row order. A stable insertion sort;
;: validated rows are capped at `process-runtime-storage-max-count`.
(define (env-windows-order [env : (& env ProcessRuntimeEnvList)]) : (__tl_dyn-array
    i64)
  (let
    [count : i64 (array-length env.slots)]
    [order : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [index : i64 0]
    (while (< index count)
      (let
        [entry : (& env ProcessRuntimeEnvEntry) (& (array-ref env.slots index))]
        [slot : i64 index]
        [moving : bool true]
        (while moving
          (if (= slot 0)
            (set! moving false)
            (let
              [previous : (& env ProcessRuntimeEnvEntry)
                (& (array-ref env.slots (array-ref order (- slot 1))))]
              (if (> (env-name-fold-compare (& previous.name) (& entry.name)) 0)
                (begin
                  (set! (array-ref order slot) (array-ref order (- slot 1)))
                  (set! slot (- slot 1)))
                (set! moving false)))))
        (set! (array-ref order slot) index))
      (set! index (+ index 1)))
    order))

;: Return the integer address of an optional command path C string, or 0.
(unsafe
  (define (maybe-cstring-addr [value : (& value ProcessRuntimeMaybeString)]) : i64
    (if value.present
      (let
        [cstr : (__tl_dyn-array u8) (io.c-string (& value.value))]
        (stdlib.process_runtime.array-u8-addr (& cstr)))
      0)))

;: Return true when an optional stdin value provides input.
(define (maybe-present? [value : (& value ProcessRuntimeMaybeString)]) : bool
  value.present)

;: Return the integer address of an optional stdin string's byte storage, or 0.
(define (maybe-data-addr [value : (& value ProcessRuntimeMaybeString)]) : i64
  (if value.present
    (unsafe
      (cast (ptr->int (string-data (& value.value))) : i64))
    0))

;: Return the byte length of an optional stdin string, or 0.
(define (maybe-len [value : (& value ProcessRuntimeMaybeString)]) : i64
  (if value.present
    (__tl_string_length (& value.value))
    0))

;; ---------------------------------------------------------------------------
;; Linux runtime (raw syscalls).
;; ---------------------------------------------------------------------------
;: Captured spawn state assembled before `fork` so the child does no allocation.
(defstruct ProcessLinuxSpawn
  (:must-use)
  (exec-addr i64)
  (argv-addr i64)
  (envp-addr i64)
  (cwd-addr i64)
  (marker-addr i64)
  (has-stdin bool)
  (stdin-data i64)
  (stdin-len i64)
  (stdin-r i64)
  (stdin-w i64)
  (stdout-fd i64)
  (stderr-fd i64)
  (exec-r i64)
  (exec-w i64)
  ;; Borrowed sealed image descriptor, or -1 to execute `exec-addr`.
  (image-fd i64)
  ;; Address of an empty C string for `execveat(AT_EMPTY_PATH)`.
  (image-path-addr i64)
  (failed bool)
  (failure-result i64))

;: Spawn state for a child that inherits the caller's stdout and stderr.
;: It omits capture descriptors while retaining the stdin and exec-failure
;: plumbing needed by the regular Linux process path.
(defstruct ProcessLinuxInheritedSpawn
  (:must-use)
  (exec-addr i64)
  (argv-addr i64)
  (envp-addr i64)
  (cwd-addr i64)
  (marker-addr i64)
  (has-stdin bool)
  (stdin-data i64)
  (stdin-len i64)
  (stdin-r i64)
  (stdin-w i64)
  (exec-r i64)
  (exec-w i64)
  (stdout-to-stderr bool)
  (failed bool)
  (failure-result i64))

;: Exact parent-side interpretation of the close-on-exec status channel.
(defenum ProcessLinuxExecStatus
  (:must-use)
  (ProcessLinuxExecSucceeded)
  (ProcessLinuxExecChildFailed i64)
  (ProcessLinuxExecChannelFailed i64))

;: Exec-channel interpretation plus the independent one-shot close outcome.
(defstruct ProcessLinuxExecOutcome
  (:must-use)
  (status ProcessLinuxExecStatus)
  (close-result i64))

;: Typed result of reading one seekable captured stream.
(defenum ProcessLinuxCaptureResult
  (:must-use)
  (ProcessLinuxCaptureOk byte_buf.ByteBuf)
  (ProcessLinuxCaptureFailed i64))

;: A private final-read snapshot of one stream and its owned binary prefix.
(defstruct ProcessCapturePrefix
  (bytes byte_buf.ByteBuf)
  (observed i64)
  (retained i64)
  (exceeded bool))

;: A failed final read cannot publish partial bytes.
(defenum ProcessCaptureError
  (CaptureInvalidCap i64)
  (CaptureWriterExclusionFailed i64)
  (CaptureLockFailed i64)
  (CaptureSeekFailed i64)
  (CapturePositionChanged i64 i64)
  (CaptureSizeChanged i64 i64)
  (CaptureReadFailed i64)
  (CaptureShortRead i64 i64)
  (CaptureInvalidReadCount i64 i64))

;: The only stream identifiers reported by the capture adapters.
(defenum ProcessCaptureStream
  (CaptureStdout)
  (CaptureStderr))

(cfg
  windows
  (defenum ProcessWindowsCaptureProtection
    (:must-use)
    (CaptureProtected)
    (CaptureProtectionFailed ProcessCaptureStream ProcessCaptureError)))

;: Per-stream live snapshot. The two files are sampled independently.
(defstruct ProcessCaptureSizes
  (stdout-bytes i64)
  (stderr-bytes i64))

;: Independent size samples or a native observation failure for one stream.
(defenum ProcessCaptureSizesResult
  (:must-use)
  (CaptureSizesOk ProcessCaptureSizes)
  (CaptureSizeFailed ProcessCaptureStream i64))

;: The owned snapshot or the reason it could not be produced.
(defenum ProcessCapturePrefixResult
  (:must-use)
  (CapturePrefixOk ProcessCapturePrefix)
  (CapturePrefixFailed ProcessCaptureError))

;: The final byte prefixes and counts after capture writers have stopped.
(defstruct ProcessCapturePrefixes
  (stdout ProcessCapturePrefix)
  (stderr ProcessCapturePrefix))

;: A complete bounded readback or the typed failure of one stream.
(defenum ProcessCapturePrefixesResult
  (:must-use)
  (CapturePrefixesOk ProcessCapturePrefixes)
  (CaptureStreamReadFailed ProcessCaptureStream ProcessCaptureError))

;: Checked output from a bounded asynchronous child.
(defstruct ProcessRuntimeCapturedOutput
  (status i64)
  (stdout ProcessCapturePrefix)
  (stderr ProcessCapturePrefix))

;: A native process failure or an error attributed to one capture stream.
(defenum ProcessRuntimeCaptureFailure
  (ProcessRuntimeCaptureProcessFailed ProcessRuntimeError)
  (ProcessRuntimeCaptureObservationFailed ProcessCaptureStream i64)
  (ProcessRuntimeCaptureReadbackFailed ProcessCaptureStream ProcessCaptureError))

;: A matching issued child's size sample or the reason it could not be read.
(defenum ProcessRuntimeCaptureSizesResult
  (:must-use)
  (ProcessRuntimeCaptureSizesReady ProcessCaptureSizes)
  (ProcessRuntimeCaptureSizesErr ProcessRuntimeCaptureFailure))

;: Bounded wait outcome. A timeout leaves the runtime authority live.
(defenum ProcessRuntimeCaptureWaitResult
  (:must-use)
  (ProcessRuntimeCaptureReady ProcessRuntimeCapturedOutput)
  (ProcessRuntimeCaptureOutputLimit ProcessRuntimeCapturedOutput)
  (ProcessRuntimeCaptureTimeout)
  (ProcessRuntimeCaptureWaitErr ProcessRuntimeCaptureFailure))

;: Result of closing the native captures after bounded readback.
(defenum ProcessRuntimeCaptureCloseStatus
  (:must-use)
  (ProcessRuntimeCapturesClosed)
  (ProcessRuntimeCaptureCloseFailed ProcessRuntimeError))

;: Completion of the exact read into already allocated storage.
(defenum ProcessCaptureReadStatus
  (:must-use)
  (CaptureReadComplete)
  (CaptureReadIncomplete ProcessCaptureError))

;: Retained storage uses a signed 32-bit byte ceiling on both hosts. Observed
;: lengths are independent of that ceiling and retain the full seek range.
(define process-capture-max-retained : i64
  2147483647)

;: Two 31-bit limits and the one-based offset fit in the magnitude. Zero
;: denotes an unbounded child, and a negative word records a limit crossing.
(define process-capture-limit-radix : i64
  2147483648)

;: Whether a checked byte capture policy is attached to the lease.
(define (capture-bounded? [claim : (& ProcessRuntimeChildClaim)]) : bool
  (!= claim.capture-limits-word 0))

;: Keep a crossed limit sticky even when native termination must be retried.
(define (capture-limit-observed? [claim : (& ProcessRuntimeChildClaim)]) : bool
  (< claim.capture-limits-word 0))

;: Decode the magnitude without the offset reserved to distinguish zero caps.
(define (capture-packed-caps [claim : (& ProcessRuntimeChildClaim)]) : i64
  (-
    (if (capture-limit-observed? claim)
      (neg claim.capture-limits-word)
      claim.capture-limits-word)
    1))

;: Configured maximum for the retained stdout prefix.
(define (capture-stdout-cap [claim : (& ProcessRuntimeChildClaim)]) : i64
  (/ (capture-packed-caps claim) process-capture-limit-radix))

;: Configured maximum for the retained stderr prefix.
(define (capture-stderr-cap [claim : (& ProcessRuntimeChildClaim)]) : i64
  (% (capture-packed-caps claim) process-capture-limit-radix))

;: Check the same retained byte range at start and before prefix allocation.
(define (capture-cap-valid? [cap : i64]) : bool
  (and (>= cap 0) (<= cap process-capture-max-retained)))

;: Bind a validated policy to a newly issued authority before exposing it to
;: callers. Both limits were checked before starting the child.
(unsafe
  (define (bind-child-capture-limits
    [authority : (&mut (Box i64))]
    [stdout-cap : i64]
    [stderr-cap : i64]) : bool
    (unsafe
      (unless
        (and (capture-cap-valid? stdout-cap) (capture-cap-valid? stderr-cap))
        (return false))
      (let
        [claim : ProcessRuntimeChildClaim
          (process-runtime-child-lease authority)]
        (unless claim.ok (return false))
        (when
          (= claim.containment 0)
          (process-runtime-child-release (& claim) authority false)
          (return false))
        (process-runtime-child-registry-lock!)
        (process-runtime-child-registry-set!
          process-runtime-child-registry-capture
          claim.slot
          (+ 1 (* stdout-cap process-capture-limit-radix) stderr-cap))
        (process-runtime-child-registry-unlock!)
        (process-runtime-child-release (& claim) authority false)
        true))))

;: Remember a crossing before requesting termination, which may fail while
;: leaving the original owner live. The active lease still holds the same caps.
(unsafe
  (define (record-child-capture-limit [claim : (& ProcessRuntimeChildClaim)]) : unit
    (unsafe
      (process-runtime-child-registry-lock!)
      (process-runtime-child-registry-set!
        process-runtime-child-registry-capture
        claim.slot
        (neg claim.capture-limits-word))
      (process-runtime-child-registry-unlock!))))

;: First execution failure plus the first later cleanup failure. Raw negative
;: syscall results stay private and no acquired descriptor or child identity is
;: retained in diagnostics.
(defstruct ProcessLinuxFailure
  (:must-use)
  (primary-operation i64)
  (primary-result i64)
  (secondary-operation i64)
  (secondary-result i64))

;: No Linux process operation has failed.
(define process-linux-operation-none : i64
  0)

;: Pre-spawn descriptor setup or `vfork` failed.
(define process-linux-operation-spawn : i64
  1)

;: A required child-side setup syscall failed before `execve`.
(define process-linux-operation-child-setup : i64
  2)

;: `execve` returned in the child.
(define process-linux-operation-exec : i64
  3)

;: The parent could not prove the exact exec-status protocol.
(define process-linux-operation-exec-channel : i64
  4)

;: Feeding the configured stdin bytes failed.
(define process-linux-operation-stdin : i64
  5)

;: Reaping the child failed.
(define process-linux-operation-wait : i64
  6)

;: Captured stdout could not be read exactly.
(define process-linux-operation-stdout : i64
  7)

;: Captured stderr could not be read exactly.
(define process-linux-operation-stderr : i64
  8)

;: Forceful direct-child termination.
(define process-linux-operation-terminate : i64
  10)

;: Closing one owned descriptor failed.
(define process-linux-operation-close : i64
  9)

;: Supervisor negotiation or process-group drain failed.
(define process-linux-operation-containment : i64
  15)

;: Child failure stage for closing the parent's exec-status read descriptor.
(define process-linux-child-stage-close-exec-read : i64
  1)

;: Child failure stage for closing the parent's stdin write descriptor.
(define process-linux-child-stage-close-stdin-write : i64
  2)

;: Child failure stage for duplicating the configured stdin descriptor.
(define process-linux-child-stage-dup-stdin : i64
  3)

;: Child failure stage for closing the child's original stdin descriptor.
(define process-linux-child-stage-close-stdin-read : i64
  4)

;: Child failure stage for duplicating the stdout capture descriptor.
(define process-linux-child-stage-dup-stdout : i64
  5)

;: Child failure stage for duplicating the stderr capture descriptor.
(define process-linux-child-stage-dup-stderr : i64
  6)

;: Child failure stage for closing the original stdout capture descriptor.
(define process-linux-child-stage-close-stdout : i64
  7)

;: Child failure stage for closing the original stderr capture descriptor.
(define process-linux-child-stage-close-stderr : i64
  8)

;: Child failure stage for changing to the configured working directory.
(define process-linux-child-stage-chdir : i64
  9)

;: Child failure stage for executing the configured program.
(define process-linux-child-stage-exec : i64
  10)

;: Child failure stage for restricting its creation mask.
(define process-linux-child-stage-umask : i64
  12)

;: Contained child could not establish its group or restore its signal mask.
(define process-linux-child-stage-containment : i64
  11)

;: Fault-hook ID for creating a parent-side pipe.
(define process-linux-syscall-pipe : i64
  1)

;: Fault-hook ID for creating a parent-side memory file.
(define process-linux-syscall-memfd : i64
  2)

;: Fault-hook ID for creating the child with `vfork`.
(define process-linux-syscall-vfork : i64
  3)

;: Fault-hook ID for closing a parent-owned descriptor.
(define process-linux-syscall-close : i64
  4)

;: Fault-hook ID for writing configured stdin bytes.
(define process-linux-syscall-stdin-write : i64
  5)

;: Fault-hook ID for reading the exec-status channel.
(define process-linux-syscall-exec-read : i64
  6)

;: Fault-hook ID for reaping a child.
(define process-linux-syscall-wait : i64
  7)

;: Fault-hook ID for seeking a captured output memory file.
(define process-linux-syscall-capture-seek : i64
  8)

;: Fault-hook ID for reading a captured output memory file.
(define process-linux-syscall-capture-read : i64
  9)

;: Fault-hook ID for blocking SIGPIPE in the calling thread's signal mask.
(define process-linux-syscall-sigpipe-block : i64
  10)

;: Fault-hook ID for sampling the calling thread's pending signals.
(define process-linux-syscall-sigpending : i64
  11)

;: Fault-hook ID for consuming a newly generated SIGPIPE without waiting.
(define process-linux-syscall-sigtimedwait : i64
  12)

;: Fault-hook ID for restoring the calling thread's prior signal mask.
(define process-linux-syscall-sigmask-restore : i64
  13)

;: Fault-hook ID for the child closing the exec-status read descriptor.
(define process-linux-child-syscall-close-exec-read : i64
  1)

;: Fault-hook ID for the child closing the stdin write descriptor.
(define process-linux-child-syscall-close-stdin-write : i64
  2)

;: Fault-hook ID for the child duplicating its stdin descriptor.
(define process-linux-child-syscall-dup-stdin : i64
  3)

;: Fault-hook ID for the child closing its original stdin descriptor.
(define process-linux-child-syscall-close-stdin-read : i64
  4)

;: Fault-hook ID for the child duplicating its stdout descriptor.
(define process-linux-child-syscall-dup-stdout : i64
  5)

;: Fault-hook ID for the child duplicating its stderr descriptor.
(define process-linux-child-syscall-dup-stderr : i64
  6)

;: Fault-hook ID for the child closing its original stdout descriptor.
(define process-linux-child-syscall-close-stdout : i64
  7)

;: Fault-hook ID for the child closing its original stderr descriptor.
(define process-linux-child-syscall-close-stderr : i64
  8)

;: Fault-hook ID for the child changing its working directory.
(define process-linux-child-syscall-chdir : i64
  9)

;: Fault-hook ID for the child's `execve` call.
(define process-linux-child-syscall-exec : i64
  10)

;: Fault-hook ID for the contained child's process group setup.
(define process-linux-child-syscall-setpgid : i64
  11)

;: Non-reaping child observation.
(define process-linux-syscall-observe : i64
  16)

;: Forceful child signal request.
(define process-linux-syscall-kill : i64
  17)

;: Fail before wait4 can change ownership.
(define process-linux-syscall-wait-before : i64
  18)

;: Synthesize a wait4 status without reaping.
(define process-linux-syscall-wait-status : i64
  19)

;: Synthesize a waitid si_code for the requested child.
(define process-linux-syscall-observe-code : i64
  20)

;: Cursor-neutral capture size sampling.
(define process-linux-syscall-capture-size : i64
  21)

;: Fault-hook ID for reading a sealed launch image's source or snapshot.
(define process-linux-syscall-image-read : i64
  22)

;: Fault-hook ID for adding sealed launch image seals.
(define process-linux-syscall-image-seal-add : i64
  23)

;: Fault-hook ID for verifying sealed launch image seals.
(define process-linux-syscall-image-seal-verify : i64
  24)

;: Sentinel distinct from every Linux syscall result.
(define process-linux-no-injection : i64
  -9223372036854775808)

;: Production-erased bridge to the optional parent-side injection state.
(define (linux-injected-result [_kind : i64]) : i64
  (cfg
    process-linux-test-hooks
    (process_linux_test_hooks.injected-result _kind)
    process-linux-no-injection))

;: Production-erased bound for deterministic short writes.
(define (linux-write-request-count [count : i64]) : i64
  (cfg
    process-linux-test-hooks
    (process_linux_test_hooks.write-request-count count)
    count))

;: Production-erased bound for deterministic short reads.
(define (linux-read-request-count [count : i64]) : i64
  (cfg
    process-linux-test-hooks
    (process_linux_test_hooks.read-request-count count)
    count))

;: Read-only child injection bridge. It performs no test counter mutation.
(define (linux-child-injected-result [_kind : i64]) : i64
  (cfg
    process-linux-test-hooks
    (process_linux_test_hooks.child-injected-result _kind)
    process-linux-no-injection))

;: Current child failure-record test mode, erased from production artifacts.
(define (linux-marker-mode) : i64
  (cfg process-linux-test-hooks (process_linux_test_hooks.marker-mode) 0))

;: Construct an empty first/secondary Linux failure record.
(define (linux-failure-none) : ProcessLinuxFailure
  (ProcessLinuxFailure
    process-linux-operation-none
    0
    process-linux-operation-none
    0))

;: Record one failure without overwriting the first operation. Only the first
;: later cleanup failure is retained, keeping the result bounded and stable.
(define (linux-failure-add
  [failure : ProcessLinuxFailure]
  [operation : i64]
  [raw-result : i64]) : ProcessLinuxFailure
  (cond
    [(= operation process-linux-operation-none) failure]
    [(= failure.primary-operation process-linux-operation-none)
      (ProcessLinuxFailure
        operation
        raw-result
        failure.secondary-operation
        failure.secondary-result)]
    [(= failure.secondary-operation process-linux-operation-none)
      (ProcessLinuxFailure
        failure.primary-operation
        failure.primary-result
        operation
        raw-result)]
    [else failure]))

;: Record an operation only when no earlier primary failure exists. Later
;: operation observations do not consume the cleanup slot; descriptor, signal
;: restoration, and reaping failures can therefore remain independently exact.
(define (linux-failure-add-primary
  [failure : ProcessLinuxFailure]
  [operation : i64]
  [raw-result : i64]) : ProcessLinuxFailure
  (if (or
    (= operation process-linux-operation-none)
    (not (= failure.primary-operation process-linux-operation-none)))
    failure
    (ProcessLinuxFailure
      operation
      raw-result
      failure.secondary-operation
      failure.secondary-result)))

;: Record cleanup independently even when it is observed before the primary
;: execution failure. A cleanup-only outcome is promoted while rendering the
;: public result; a later execution failure retains this slot as secondary.
(define (linux-failure-add-cleanup
  [failure : ProcessLinuxFailure]
  [operation : i64]
  [raw-result : i64]) : ProcessLinuxFailure
  (if (or
    (= operation process-linux-operation-none)
    (not (= failure.secondary-operation process-linux-operation-none)))
    failure
    (ProcessLinuxFailure
      failure.primary-operation
      failure.primary-result
      operation
      raw-result)))

;: Promote a cleanup-only failure to the primary slot before exposing it.
(define (linux-failure-normalize [failure : ProcessLinuxFailure]) : ProcessLinuxFailure
  (if (and
    (= failure.primary-operation process-linux-operation-none)
    (not (= failure.secondary-operation process-linux-operation-none)))
    (ProcessLinuxFailure
      failure.secondary-operation
      failure.secondary-result
      process-linux-operation-none
      0)
    failure))

;: True when a primary Linux execution/lifecycle failure is recorded.
(define (linux-failure-present? [failure : (& failure ProcessLinuxFailure)]) : bool
  (or
    (not (= failure.primary-operation process-linux-operation-none))
    (not (= failure.secondary-operation process-linux-operation-none))))

;: Stable operation spelling used only when returning a structured error.
(define (linux-operation-name [operation : i64]) : String
  (cond
    [(= operation process-linux-operation-spawn) "spawn"]
    [(= operation process-linux-operation-child-setup) "child setup"]
    [(= operation process-linux-operation-exec) "exec"]
    [(= operation process-linux-operation-exec-channel) "exec status"]
    [(= operation process-linux-operation-stdin) "stdin"]
    [(= operation process-linux-operation-wait) "wait"]
    [(= operation process-linux-operation-stdout) "stdout capture"]
    [(= operation process-linux-operation-stderr) "stderr capture"]
    [(= operation process-linux-operation-close) "close"]
    [(= operation process-linux-operation-containment) "containment drain"]
    [(= operation process-linux-operation-terminate) "terminate"]
    [else "process"]))

;: Render a bounded diagnostic while keeping raw results in the typed internal
;: record. Existing ordinary spawn/wait messages remain byte-identical.
(define (linux-failure-message [failure : (& failure ProcessLinuxFailure)]) : String
  (let
    [base : String
      (cond
        [(or
            (= failure.primary-operation process-linux-operation-spawn)
            (= failure.primary-operation process-linux-operation-exec))
          "process: spawn failed"]
        [(= failure.primary-operation process-linux-operation-wait)
          "process: wait failed"]
        [else
          (str_cat.str-cat
            "process: "
            (linux-operation-name failure.primary-operation)
            " failed ("
            (string.int->string failure.primary-result)
            ")")])]
    (if (= failure.secondary-operation process-linux-operation-none)
      base
      (str_cat.str-cat
        base
        "; cleanup: "
        (linux-operation-name failure.secondary-operation)
        " failed ("
        (string.int->string failure.secondary-result)
        ")"))))

;: Spawn/setup/protocol failures retain the public spawn category; lifecycle,
;: stream, and close failures retain the public wait category.
(define (linux-failure-is-spawn? [failure : (& failure ProcessLinuxFailure)]) : bool
  (or
    (= failure.primary-operation process-linux-operation-spawn)
    (= failure.primary-operation process-linux-operation-child-setup)
    (= failure.primary-operation process-linux-operation-exec)
    (= failure.primary-operation process-linux-operation-exec-channel)))

;: Convert a typed Linux failure to the existing captured-output result model.
(define (linux-failure-output [failure : ProcessLinuxFailure]) : ResultProcessRuntimeOutput
  (let
    [normalized : ProcessLinuxFailure (linux-failure-normalize failure)]
    [message : String (linux-failure-message (& normalized))]
    (if (linux-failure-is-spawn? (& normalized))
      (stdlib.process_runtime.output-spawn-failed message)
      (stdlib.process_runtime.output-wait-failed message))))

;: Convert a typed Linux failure to the existing async-start result model.
(define (linux-failure-child [failure : ProcessLinuxFailure]) : ResultProcessRuntimeChild
  (let
    [normalized : ProcessLinuxFailure (linux-failure-normalize failure)]
    [message : String (linux-failure-message (& normalized))]
    (if (linux-failure-is-spawn? (& normalized))
      (stdlib.process_runtime.child-spawn-failed message)
      (stdlib.process_runtime.child-wait-failed message))))

;: Raw `pipe2(O_CLOEXEC)`. Pipe creation is atomic and is not retried.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-pipe [address : i64]) : i64
    (let
      [injected : i64 (linux-injected-result process-linux-syscall-pipe)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 293 address 524288)))))))

;: Raw `memfd_create`. Creation failure has no partial descriptor to clean up.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-memfd [name-address : i64] [flags : i64]) : i64
    (let
      [injected : i64 (linux-injected-result process-linux-syscall-memfd)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 319 name-address flags)))))))

;: Resolve only the optional `vfork` fault before entering the shared-stack
;: syscall. The actual syscall must remain inline in the owning spawn frame:
;: returning through a helper after `vfork` lets the child overwrite the
;: suspended parent's helper return address.
(define (linux-vfork-injected-result) : i64
  (linux-injected-result process-linux-syscall-vfork))

;: Raw parent-side Linux close. The descriptor is attempted exactly once and
;: never retried after EINTR because Linux releases the descriptor number early.
;: Injected failures perform the real close first so the native gate cannot leak.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-close [fd : i64]) : i64
    (let
      [injected : i64 (linux-injected-result process-linux-syscall-close)]
      (if (not (= injected process-linux-no-injection))
        (begin
          (cfg
            windows
            unit
            (unsafe
              (syscall 3 fd)))
          injected)
        (cfg
          windows
          -38
          (unsafe
            (syscall 3 fd)))))))

;: Close one owned parent descriptor exactly once, returning its raw result.
(unsafe
  (define (linux-close-if [fd : i64]) : i64
    (if (< fd 0)
      0
      (unsafe
        (stdlib.process_runtime.linux-raw-close fd)))))

;: Raw stdin write, optionally bounded by the focused short-write hook.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-stdin-write [fd : i64] [address : i64] [count : i64]) : i64
    (let
      [injected : i64 (linux-injected-result process-linux-syscall-stdin-write)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 1 fd address (linux-write-request-count count))))))))

;: Raw exec-status read, optionally bounded by the focused short-read hook.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-exec-read [fd : i64] [address : i64] [count : i64]) : i64
    (let
      [injected : i64 (linux-injected-result process-linux-syscall-exec-read)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 0 fd address (linux-read-request-count count))))))))

;: Raw wait4 with separate hooks for pre-reap errors and errors after a real wait.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-wait [pid : i64] [status-address : i64] [options : i64]) : i64
    (cfg
      windows
      -38
      (unsafe
        (let
          [injected : i64 (linux-injected-result process-linux-syscall-wait)]
          [before : i64
            (linux-injected-result process-linux-syscall-wait-before)]
          [status : i64
            (linux-injected-result process-linux-syscall-wait-status)]
          (when (= injected -4) (return injected))
          (when (!= before process-linux-no-injection) (return before))
          (when
            (!= status process-linux-no-injection)
            (ptr-write!
              (int->ptr (cast status-address : u64) : (MutPtr i32))
              (cast (neg status) : i32))
            (return pid))
          (let
            [result : i64 (syscall 61 pid status-address options 0)]
            (if (and (= result pid) (!= injected process-linux-no-injection))
              injected
              result)))))))

;: Raw capture seek used for both end discovery and rewind.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-capture-seek [fd : i64] [offset : i64] [whence : i64]) : i64
    (let
      [injected : i64
        (linux-injected-result process-linux-syscall-capture-seek)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 8 fd offset whence)))))))

;: Raw capture read, optionally bounded by the focused short-read hook.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-capture-read [fd : i64] [address : i64] [count : i64]) : i64
    (let
      [injected : i64
        (linux-injected-result process-linux-syscall-capture-read)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 0 fd address (linux-read-request-count count))))))))

;: The SIGPIPE bit of a Linux `sigset_t` (signal 13 is bit 12).
(define process-linux-sigpipe-set : u64
  4096)

;: Raw `rt_sigprocmask` on the calling thread only. `kind` names the call
;: site's fault hook. An injected restore failure still restores the real mask
;: first, so the native gate never leaves SIGPIPE blocked.
(unsafe
  (define (linux-raw-sigmask
    [kind : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [how : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [set-address : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [old-address : i64]) : i64
    (let
      [injected : i64 (linux-injected-result kind)]
      (if (not (= injected process-linux-no-injection))
        (begin
          (when
            (= kind process-linux-syscall-sigmask-restore)
            (let
              [_restored : i64
                (cfg
                  windows
                  -38
                  (unsafe
                    (syscall 14 how set-address old-address 8)))]
              unit))
          injected)
        (cfg
          windows
          -38
          (unsafe
            (syscall 14 how set-address old-address 8)))))))

;: Raw `rt_sigpending`: signals pending for the calling thread or the process.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-sigpending [set-address : i64]) : i64
    (let
      [injected : i64 (linux-injected-result process-linux-syscall-sigpending)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 127 set-address 8)))))))

;: Raw zero-timeout `rt_sigtimedwait`. An injected failure still consumes the
;: real signal first, so the native gate cannot later die of it.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-raw-sigtimedwait [set-address : i64] [timeout-address : i64]) : i64
    (let
      [injected : i64
        (linux-injected-result process-linux-syscall-sigtimedwait)]
      (if (not (= injected process-linux-no-injection))
        (begin
          (cfg
            windows
            unit
            (unsafe
              (syscall 128 set-address 0 timeout-address 8)))
          injected)
        (cfg
          windows
          -38
          (unsafe
            (syscall 128 set-address 0 timeout-address 8)))))))

;: A raw result that must be exactly zero: errors pass through and any other
;: value is impossible (`EPROTO`).
(define (linux-zero-result [result : i64]) : i64
  (cond [(= result 0) 0] [(< result 0) result] [else -71]))

;: Consume the SIGPIPE a broken-pipe write just raised on this thread, without
;: waiting. None pending (`EAGAIN`, as after an injected EPIPE) is success;
;: EINTR retries. Returns 0 or the failing raw result.
(unsafe
  (define (linux-consume-sigpipe [set-address : i64]) : i64
    (let
      [timeout : (__tl_dyn-array u64) (__tl_make-array u64 2)]
      [result : i64 -4]
      (while (= result -4)
        (set!
          result
          (unsafe
            (stdlib.process_runtime.linux-raw-sigtimedwait
              set-address
              (stdlib.process_runtime.array-u64-addr (& timeout))))))
      (cond
        [(or (= result 13) (= result -11)) 0]
        [(< result 0) result]
        [else -71]))))

;: Build a NUL-terminated `char**` argv (argv[0] = `exec-addr`) and return its
;: integer address.
(unsafe
  (define (linux-build-argv
    [exec-addr : i64]
    [argv : (& argv ProcessRuntimeStringList)]) : i64
    (let
      [argc : i64 (stdlib.process_runtime.args-count argv)]
      [layout-count : i64 (process-runtime-checked-layout-add argc 2)]
      [arr : (__tl_dyn-array u64) (__tl_make-array u64 layout-count)]
      [index : i64 0]
      (set! (array-ref arr 0) (cast exec-addr : u64))
      (while (< index argc)
        (set!
          (array-ref arr (+ index 1))
          (unsafe
            (cast
              (ptr->int
                (io.array-const-ptr
                  (io.c-string (& (array-ref argv.slots index)))))
              : u64)))
        (set! index (+ index 1)))
      (set! (array-ref arr (+ argc 1)) (cast 0 : u64))
      (stdlib.process_runtime.array-u64-addr (& arr)))))

;: Count inherited environment entries not overridden by `ov`.
(unsafe
  (define (linux-count-inherited
    [environ : (Ptr (Ptr u8))]
    [ov : (& ov (__tl_dyn-array u64))]) : i64
    (let
      [i : i64 0]
      [count : i64 0]
      [done : bool false]
      (while (not done)
        (let
          [entry : (Ptr u8)
            (unsafe
              (ptr-read (ptr-offset environ i)))]
          (if (ptr-null? entry)
            (set! done true)
            (begin
              (if (not
                (unsafe
                  (stdlib.process_runtime.inherited-overridden? entry ov false)))
                (set! count (process-runtime-checked-layout-add count 1))
                unit)
              (set! i (+ i 1))))))
      count)))

;: Build the `char**` envp holding exactly the `env` rows, in row order, and
;: return its integer address. The parent environment is not read; zero rows
;: give an allocated array whose only slot is the terminating null.
(unsafe
  (define (linux-build-exact-envp [env : (& env ProcessRuntimeEnvList)]) : i64
    (let
      [ov : (__tl_dyn-array u64)
        (unsafe
          (stdlib.process_runtime.build-override-cstrings env))]
      [ovc : i64 (array-length ov)]
      [arr : (__tl_dyn-array u64)
        (__tl_make-array u64 (process-runtime-checked-layout-add ovc 1))]
      [k : i64 0]
      (while (< k ovc)
        (set! (array-ref arr k) (array-ref ov k))
        (set! k (+ k 1)))
      (set! (array-ref arr ovc) (cast 0 : u64))
      (stdlib.process_runtime.array-u64-addr (& arr)))))

;: Build the `char**` envp for `env` under environment policy code `policy`
;: and return its integer address. The entry points have already rejected an
;: unknown code.
(unsafe
  (define (linux-build-policy-envp
    [policy : i64]
    [env : (& env ProcessRuntimeEnvList)]) : i64
    (unsafe
      (if (= policy process-runtime-env-exact)
        (stdlib.process_runtime.linux-build-exact-envp env)
        (stdlib.process_runtime.linux-build-envp env)))))

;: Build the `char**` envp for `env` (inherited minus overrides, plus overrides)
;: and return its integer address; an empty override list reuses the inherited
;: environment array directly.
(unsafe
  (define (linux-build-envp [env : (& env ProcessRuntimeEnvList)]) : i64
    (unsafe
      (let
        [ov : (__tl_dyn-array u64)
          (unsafe
            (stdlib.process_runtime.build-override-cstrings env))]
        [ovc : i64 (array-length ov)]
        (if (= ovc 0)
          (unsafe
            (cast
              (ptr->int
                (ptr-cast (stdlib.process_runtime.linux-envp) : (Ptr u8)))
              : i64))
          (let
            [environ : (Ptr (Ptr u8))
              (unsafe
                (ptr-cast (stdlib.process_runtime.linux-envp) : (Ptr (Ptr u8))))]
            [inh : i64
              (unsafe
                (stdlib.process_runtime.linux-count-inherited environ ov))]
            [base-count : i64 (process-runtime-checked-layout-add inh ovc)]
            [layout-count : i64
              (process-runtime-checked-layout-add base-count 1)]
            [arr : (__tl_dyn-array u64) (__tl_make-array u64 layout-count)]
            [w : i64 0]
            [i : i64 0]
            [k : i64 0]
            [done : bool false]
            (while (not done)
              (let
                [entry : (Ptr u8)
                  (unsafe
                    (ptr-read (ptr-offset environ i)))]
                (if (ptr-null? entry)
                  (set! done true)
                  (begin
                    (when
                      (not
                        (stdlib.process_runtime.inherited-overridden?
                          entry
                          ov
                          false))
                      (set!
                        (array-ref arr w)
                        (unsafe
                          (cast (ptr->int entry) : u64)))
                      (set! w (+ w 1)))
                    (set! i (+ i 1))))))
            (while (< k ovc)
              (unless
                (array-ref env.slots k).unset?
                (set! (array-ref arr w) (array-ref ov k))
                (set! w (+ w 1)))
              (set! k (+ k 1)))
            (set! (array-ref arr w) (cast 0 : u64))
            (stdlib.process_runtime.array-u64-addr (& arr))))))))

;: Decode a `wait4` status word into the process exit status: a terminating
;: signal becomes `128 + signal`, otherwise the low byte of the exit code.
(define (decode-status [status : i32]) : i64
  (let
    [value : i64 (cast status : i64)]
    [signal : i64 (bit-and value 0x7f)]
    (if (not (= signal 0))
      (+ 128 signal)
      (bit-and (shr value 8) 0xff))))

;: Write `len` bytes at `data-addr` to `fd`. EINTR retries without progress and
;: positive partial writes advance exactly; zero/impossible progress fails.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-write-all [fd : i64] [data-addr : i64] [len : i64]) : i64
    (cfg
      windows
      -1
      (let
        [off : i64 0]
        [result : i64 0]
        [done : bool false]
        (while (and (not done) (< off len))
          (let
            [written : i64
              (unsafe
                (stdlib.process_runtime.linux-raw-stdin-write
                  fd
                  (+ data-addr off)
                  (- len off)))]
            (cond
              [(= written -4) unit]
              [(< written 0)
                (set! result written)
                (set! done true)]
              [(or (= written 0) (> written (- len off)))
                (set! result -71)
                (set! done true)]
              [else (set! off (+ off written))])))
        result))))

;: Copy `data-addr`/`len` into a close-on-exec memfd and rewind it, so an
;: asynchronous start never blocks on a child that does not read its input.
;: Return the descriptor, or a negative errno after closing any partial one.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-stdin-memfd [data-addr : i64] [len : i64]) : i64
    (cfg
      windows
      -38
      (unsafe
        (let
          [name : (__tl_dyn-array u8) (io.c-string "typelisp-process-stdin")]
          [fd : i64
            (stdlib.process_runtime.linux-raw-memfd
              (stdlib.process_runtime.array-u8-addr (& name))
              1)]
          (if (< fd 0)
            fd
            (let
              [written : i64
                (stdlib.process_runtime.linux-write-all fd data-addr len)]
              [rewound : i64
                (if (< written 0)
                  written
                  (stdlib.process_runtime.linux-raw-capture-seek fd 0 0))]
              (if (< rewound 0)
                (let
                  [_closed : i64 (stdlib.process_runtime.linux-close-if fd)]
                  rewound)
                fd))))))))

;: Feed `data-addr`/`len` to the child stdin pipe with SIGPIPE blocked in the
;: calling thread's mask only; the process-wide disposition is never changed.
;: A broken pipe is tolerated: the SIGPIPE it raised is consumed unless SIGPIPE
;: was already pending before the write, and the exact prior thread mask is
;: restored. Returns 0 when input was delivered (or a broken pipe was
;: tolerated). The returned state preserves the first primary error and any
;: later mask-restoration or descriptor-close failure.
(unsafe
  (define (linux-feed-stdin
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [has-stdin : bool]
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [stdin-r : i64]
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [stdin-w : i64]
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [data-addr : i64]
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [len : i64]
    [failure : ProcessLinuxFailure]) : ProcessLinuxFailure
    (cfg
      windows
      (linux-failure-add-primary failure process-linux-operation-stdin -38)
      (unsafe
        (if (not has-stdin)
          failure
          (begin
            (set!
              failure
              (linux-record-close
                failure
                (stdlib.process_runtime.linux-close-if stdin-r)))
            (let
              [sigpipe : (__tl_dyn-array u64) (__tl_make-array u64 1)]
              [previous : (__tl_dyn-array u64) (__tl_make-array u64 1)]
              [pending : (__tl_dyn-array u64) (__tl_make-array u64 1)]
              [sigpipe-address : i64
                (stdlib.process_runtime.array-u64-addr (& sigpipe))]
              [previous-address : i64
                (stdlib.process_runtime.array-u64-addr (& previous))]
              (set! (array-ref sigpipe 0) process-linux-sigpipe-set)
              (let
                [blocked : i64
                  (linux-zero-result
                    (unsafe
                      (stdlib.process_runtime.linux-raw-sigmask
                        process-linux-syscall-sigpipe-block
                        0
                        sigpipe-address
                        previous-address)))]
                [sampled : i64
                  (if (< blocked 0)
                    blocked
                    (linux-zero-result
                      (unsafe
                        (stdlib.process_runtime.linux-raw-sigpending
                          (stdlib.process_runtime.array-u64-addr (& pending))))))]
                (if (< sampled 0)
                  (set!
                    failure
                    (linux-failure-add-primary
                      failure
                      process-linux-operation-stdin
                      sampled))
                  (let
                    [written : i64
                      (stdlib.process_runtime.linux-write-all
                        stdin-w
                        data-addr
                        len)]
                    [consumed : i64
                      (if (and
                        (= written -32)
                        (=
                          (bit-and
                            (array-ref pending 0)
                            process-linux-sigpipe-set)
                          (cast 0 : u64)))
                        (stdlib.process_runtime.linux-consume-sigpipe
                          sigpipe-address)
                        0)]
                    (cond
                      [(and (< written 0) (not (= written -32)))
                        (set!
                          failure
                          (linux-failure-add-primary
                            failure
                            process-linux-operation-stdin
                            written))]
                      [(< consumed 0)
                        (set!
                          failure
                          (linux-failure-add-primary
                            failure
                            process-linux-operation-stdin
                            consumed))]
                      [else unit])))
                (set!
                  failure
                  (linux-record-close
                    failure
                    (stdlib.process_runtime.linux-close-if stdin-w)))
                (when
                  (= blocked 0)
                  (let
                    [restored : i64
                      (linux-zero-result
                        (unsafe
                          (stdlib.process_runtime.linux-raw-sigmask
                            process-linux-syscall-sigmask-restore
                            2
                            previous-address
                            0)))]
                    (when
                      (< restored 0)
                      (set!
                        failure
                        (linux-failure-add-cleanup
                          failure
                          process-linux-operation-stdin
                          restored)))))
                failure))))))))

;: Assemble argv/envp/cwd/marker C strings and open the capture descriptors
;: (memfd stdout/stderr, optional stdin, and the exec-failure pipe) before
;: spawning. `stdin-file` stores supplied stdin in a rewound memfd instead of a
;: pipe that the parent feeds after spawning. `failed` records a pre-spawn OS error. The caller must have
;: established the validated-command boundary.
(unsafe
  (define (linux-prepare
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [command : ProcessRuntimeCommand]
    ;; lint-allow: unused-variable -- Linux-only memfd flags
    [capture-flags : i64]
    ;; lint-allow: unused-variable -- Linux-only stdin storage selector
    [stdin-file : bool]) : ProcessLinuxSpawn
    (cfg
      windows
      (ProcessLinuxSpawn 0 0 0 0 0 false 0 0 -1 -1 -1 -1 -1 -1 -1 0 true -38)
      (unsafe
        (let
          [exec-cstr : (__tl_dyn-array u8)
            (io.c-string
              (stdlib.process_runtime.command-executable (& command)))]
          [exec-addr : i64 (stdlib.process_runtime.array-u8-addr (& exec-cstr))]
          [argv-addr : i64
            (stdlib.process_runtime.linux-build-argv
              exec-addr
              (stdlib.process_runtime.command-argv (& command)))]
          [envp-addr : i64
            (stdlib.process_runtime.linux-build-policy-envp
              (stdlib.process_runtime.command-env-policy (& command))
              (stdlib.process_runtime.command-env (& command)))]
          [cwd-addr : i64
            (unsafe
              (stdlib.process_runtime.maybe-cstring-addr
                (stdlib.process_runtime.command-cwd (& command))))]
          [marker-cstr : (__tl_dyn-array u8)
            (io.c-string
              "BAD!0000TLX!1000TLX!2000TLX!3000TLX!4000TLX!5000TLX!6000TLX!7000TLX!8000TLX!9000TLX!A000TLX!B000TLX!C000")]
          [marker-addr : i64
            (stdlib.process_runtime.array-u8-addr (& marker-cstr))]
          [has-stdin : bool
            (stdlib.process_runtime.maybe-present?
              (stdlib.process_runtime.command-stdin (& command)))]
          [stdin-data : i64
            (stdlib.process_runtime.maybe-data-addr
              (stdlib.process_runtime.command-stdin (& command)))]
          [stdin-len : i64
            (stdlib.process_runtime.maybe-len
              (stdlib.process_runtime.command-stdin (& command)))]
          [stdin-r : i64 -1]
          [stdin-w : i64 -1]
          [stdout-fd : i64 -1]
          [stderr-fd : i64 -1]
          [exec-r : i64 -1]
          [exec-w : i64 -1]
          [failed : bool false]
          [failure-result : i64 0]
          [pbuf : (__tl_dyn-array i32) (__tl_make-array i32 2)]
          [ebuf : (__tl_dyn-array i32) (__tl_make-array i32 2)]
          (cond
            [(and has-stdin stdin-file)
              (let
                [fd : i64
                  (unsafe
                    (stdlib.process_runtime.linux-stdin-memfd
                      stdin-data
                      stdin-len))]
                (if (< fd 0)
                  (begin
                    (set! failed true)
                    (set! failure-result fd))
                  (set! stdin-r fd)))]
            [has-stdin
              (let
                [result : i64
                  (unsafe
                    (stdlib.process_runtime.linux-raw-pipe
                      (stdlib.process_runtime.array-i32-addr (& pbuf))))]
                (if (< result 0)
                  (begin
                    (set! failed true)
                    (set! failure-result result))
                  (begin
                    (set! stdin-r (cast (array-ref pbuf 0) : i64))
                    (set! stdin-w (cast (array-ref pbuf 1) : i64)))))]
            [else unit])
          (if (not failed)
            (let
              [stdout-name : (__tl_dyn-array u8)
                (io.c-string "typelisp-process-stdout")]
              [fd : i64
                (unsafe
                  (stdlib.process_runtime.linux-raw-memfd
                    (stdlib.process_runtime.array-u8-addr (& stdout-name))
                    capture-flags))]
              (if (< fd 0)
                (begin
                  (set! failed true)
                  (set! failure-result fd))
                (set! stdout-fd fd)))
            unit)
          (if (not failed)
            (let
              [stderr-name : (__tl_dyn-array u8)
                (io.c-string "typelisp-process-stderr")]
              [fd : i64
                (unsafe
                  (stdlib.process_runtime.linux-raw-memfd
                    (stdlib.process_runtime.array-u8-addr (& stderr-name))
                    capture-flags))]
              (if (< fd 0)
                (begin
                  (set! failed true)
                  (set! failure-result fd))
                (set! stderr-fd fd)))
            unit)
          (if (not failed)
            (let
              [result : i64
                (unsafe
                  (stdlib.process_runtime.linux-raw-pipe
                    (stdlib.process_runtime.array-i32-addr (& ebuf))))]
              (if (< result 0)
                (begin
                  (set! failed true)
                  (set! failure-result result))
                (begin
                  (set! exec-r (cast (array-ref ebuf 0) : i64))
                  (set! exec-w (cast (array-ref ebuf 1) : i64)))))
            unit)
          (ProcessLinuxSpawn
            exec-addr
            argv-addr
            envp-addr
            cwd-addr
            marker-addr
            has-stdin
            stdin-data
            stdin-len
            stdin-r
            stdin-w
            stdout-fd
            stderr-fd
            exec-r
            exec-w
            command.exec-image
            (+ exec-addr (- (array-length exec-cstr) 1))
            failed
            failure-result))))))

;: Assemble the Linux inherited-stream spawn state. This has the same command,
;: cwd, environment, stdin, and exec-failure setup as `linux-prepare`, but
;: deliberately creates no stdout/stderr capture descriptors. The caller must
;: have established the validated-command boundary.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-prepare-inherit [command : ProcessRuntimeCommand]) : ProcessLinuxInheritedSpawn
    (cfg
      windows
      (ProcessLinuxInheritedSpawn
        0
        0
        0
        0
        0
        false
        0
        0
        -1
        -1
        -1
        -1
        false
        true
        -38)
      (unsafe
        (let
          [exec-cstr : (__tl_dyn-array u8)
            (io.c-string
              (stdlib.process_runtime.command-executable (& command)))]
          [exec-addr : i64 (stdlib.process_runtime.array-u8-addr (& exec-cstr))]
          [argv-addr : i64
            (stdlib.process_runtime.linux-build-argv
              exec-addr
              (stdlib.process_runtime.command-argv (& command)))]
          [envp-addr : i64
            (stdlib.process_runtime.linux-build-policy-envp
              (stdlib.process_runtime.command-env-policy (& command))
              (stdlib.process_runtime.command-env (& command)))]
          [cwd-addr : i64
            (unsafe
              (stdlib.process_runtime.maybe-cstring-addr
                (stdlib.process_runtime.command-cwd (& command))))]
          [marker-cstr : (__tl_dyn-array u8)
            (io.c-string
              "BAD!0000TLX!1000TLX!2000TLX!3000TLX!4000TLX!5000TLX!6000TLX!7000TLX!8000TLX!9000TLX!A000")]
          [marker-addr : i64
            (stdlib.process_runtime.array-u8-addr (& marker-cstr))]
          [has-stdin : bool
            (stdlib.process_runtime.maybe-present?
              (stdlib.process_runtime.command-stdin (& command)))]
          [stdin-data : i64
            (stdlib.process_runtime.maybe-data-addr
              (stdlib.process_runtime.command-stdin (& command)))]
          [stdin-len : i64
            (stdlib.process_runtime.maybe-len
              (stdlib.process_runtime.command-stdin (& command)))]
          [stdin-r : i64 -1]
          [stdin-w : i64 -1]
          [exec-r : i64 -1]
          [exec-w : i64 -1]
          [stdout-to-stderr : bool command.inherit-stdout-to-stderr]
          ;; Check stderr before a private pipe can occupy its descriptor.
          [failure-result : i64
            (if stdout-to-stderr
              (syscall 72 2 1 0)
              0)]
          [failed : bool (< failure-result 0)]
          [pbuf : (__tl_dyn-array i32) (__tl_make-array i32 2)]
          [ebuf : (__tl_dyn-array i32) (__tl_make-array i32 2)]
          (if (and has-stdin (not failed))
            (let
              [result : i64
                (unsafe
                  (stdlib.process_runtime.linux-raw-pipe
                    (stdlib.process_runtime.array-i32-addr (& pbuf))))]
              (if (< result 0)
                (begin
                  (set! failed true)
                  (set! failure-result result))
                (begin
                  (set! stdin-r (cast (array-ref pbuf 0) : i64))
                  (set! stdin-w (cast (array-ref pbuf 1) : i64)))))
            unit)
          (if (not failed)
            (let
              [result : i64
                (unsafe
                  (stdlib.process_runtime.linux-raw-pipe
                    (stdlib.process_runtime.array-i32-addr (& ebuf))))]
              (if (< result 0)
                (begin
                  (set! failed true)
                  (set! failure-result result))
                (begin
                  (set! exec-r (cast (array-ref ebuf 0) : i64))
                  (set! exec-w (cast (array-ref ebuf 1) : i64)))))
            unit)
          ;; With stdin and stdout closed, pipe2 can place the exec-status
          ;; writer on fd 1. Keep it close-on-exec and outside stdio.
          (when
            (and (not failed) stdout-to-stderr (= exec-w 1))
            (let
              [writer : i64 (syscall 72 exec-w 1030 3)]
              (set!
                failure-result
                (if (< writer 0)
                  writer
                  (let
                    [old-writer : i64 exec-w]
                    (set! exec-w writer)
                    (linux-close-if old-writer))))
              (set! failed (< failure-result 0))))
          (ProcessLinuxInheritedSpawn
            exec-addr
            argv-addr
            envp-addr
            cwd-addr
            marker-addr
            has-stdin
            stdin-data
            stdin-len
            stdin-r
            stdin-w
            exec-r
            exec-w
            stdout-to-stderr
            failed
            failure-result))))))

;: Record a close result as the next failure without retrying the descriptor.
(define (linux-record-close [failure : ProcessLinuxFailure] [result : i64]) : ProcessLinuxFailure
  (if (< result 0)
    (linux-failure-add-cleanup failure process-linux-operation-close result)
    failure))

;: Close every descriptor recorded in a spawn struct exactly once.
(unsafe
  (define (linux-cleanup-spawn
    [spawn : ProcessLinuxSpawn]
    [failure : ProcessLinuxFailure]) : ProcessLinuxFailure
    (unsafe
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.stdin-r)))
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.stdin-w)))
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.stdout-fd)))
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.stderr-fd)))
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.exec-r)))
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.exec-w)))
      failure)))

;: Close every descriptor in an inherited-stream spawn state before a failed
;: Linux spawn returns to its caller.
(unsafe
  (define (linux-cleanup-inherited-spawn
    [spawn : ProcessLinuxInheritedSpawn]
    [failure : ProcessLinuxFailure]) : ProcessLinuxFailure
    (unsafe
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.stdin-r)))
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.stdin-w)))
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.exec-r)))
      (set!
        failure
        (linux-record-close
          failure
          (stdlib.process_runtime.linux-close-if spawn.exec-w)))
      failure)))

;: Issue one child-side close exactly once. Close is never retried after EINTR.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-child-close [kind : i64] [fd : i64]) : i64
    (let
      [injected : i64 (linux-child-injected-result kind)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 3 fd)))))))

;: Install one child standard descriptor, retrying only on EINTR. When the
;: source already has the destination number, clear its pipe2 `FD_CLOEXEC`
;: flag with `fcntl(F_SETFD)` because `dup2(fd, fd)` would leave the flag set.
;: Injected EINTR is consumed once so the native gate exercises progress
;: without child writes to hook counters.
(unsafe
  (define (linux-child-dup2-retry
    [kind : i64]
    [old-fd : i64]
    [new-fd : i64]
    [allow-injection : bool]) : i64
    (let
      [injected : i64
        (if allow-injection
          (linux-child-injected-result kind)
          process-linux-no-injection)]
      [result : i64
        (if (not (= injected process-linux-no-injection))
          injected
          (cfg
            windows
            -38
            (if (= old-fd new-fd)
              (unsafe
                (syscall 72 old-fd 2 0))
              (unsafe
                (syscall 33 old-fd new-fd)))))]
      (if (= result -4)
        (unsafe
          (linux-child-dup2-retry kind old-fd new-fd false))
        result))))

;: Retry child chdir only on EINTR; the immutable C path remains unchanged.
(unsafe
  (define (linux-child-chdir-retry [path : i64] [allow-injection : bool]) : i64
    (let
      [injected : i64
        (if allow-injection
          (linux-child-injected-result process-linux-child-syscall-chdir)
          process-linux-no-injection)]
      [result : i64
        (if (not (= injected process-linux-no-injection))
          injected
          (cfg
            windows
            -38
            (unsafe
              (syscall 80 path))))]
      (if (= result -4)
        (unsafe
          (linux-child-chdir-retry path false))
        result))))

;: Issue execve once, or `execveat(image, "", AT_EMPTY_PATH)` for a sealed
;: image descriptor. A returned result is always a child failure.
(unsafe
  (define (linux-child-execve
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [exec-address : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [argv-address : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [envp-address : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [image-fd : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [image-path-address : i64]) : i64
    (let
      [injected : i64
        (linux-child-injected-result process-linux-child-syscall-exec)]
      (if (not (= injected process-linux-no-injection))
        injected
        (cfg
          windows
          -38
          (unsafe
            (if (< image-fd 0)
              (syscall 59 exec-address argv-address envp-address)
              (syscall
                322
                image-fd
                image-path-address
                argv-address
                envp-address
                4096))))))))

;: Write a small child failure record completely. The only retry is EINTR and
;: every positive partial result advances the record pointer.
(unsafe
  (define (linux-child-write-record
    [fd : i64]
    [address : i64]
    [length : i64]
    [offset : i64]
    [inject-eintr : bool]) : bool
    (if (>= offset length)
      true
      (if inject-eintr
        (unsafe
          (linux-child-write-record fd address length offset false))
        (let
          [remaining : i64 (- length offset)]
          ;; lint-allow: unused-variable -- Linux-only syscall argument
          [requested : i64
            (if (and (= (linux-marker-mode) 4) (> remaining 3))
              3
              remaining)]
          [written : i64
            (cfg
              windows
              -38
              (unsafe
                (syscall 1 fd (+ address offset) requested)))]
          (cond
            [(= written -4)
              (unsafe
                (linux-child-write-record fd address length offset false))]
            [(<= written 0) false]
            [(> written remaining) false]
            [else
              (unsafe
                (linux-child-write-record
                  fd
                  address
                  length
                  (+ offset written)
                  false))]))))))

;: Child failure path: write one exact bounded stage record when possible and
;: exit through `_exit(127)`. It never returns to parent/application control.
(unsafe
  (define (linux-child-fail
    [exec-w : i64]
    [record-base-address : i64]
    [stage : i64]) : never
    (unsafe
      (cfg
        windows
        (stdlib.process_runtime.linux-child-fail
          exec-w
          record-base-address
          stage)
        (let
          [mode : i64 (linux-marker-mode)]
          [record-address : i64
            (if (= mode 2)
              record-base-address
              (+ record-base-address (* stage 8)))]
          [record-length : i64 (cond [(= mode 1) 4] [(= mode 3) 9] [else 8])]
          (unsafe
            (linux-child-write-record
              exec-w
              record-address
              record-length
              0
              (= mode 5)))
          (unsafe
            (syscall 60 127))
          (stdlib.process_runtime.linux-child-fail
            exec-w
            record-base-address
            stage))))))

;: Child path after vfork (syscalls only, no allocation or parent-memory writes):
;: wire stdin/stdout/stderr, chdir, then `execve`. Never returns.
(unsafe
  (define (linux-exec-child
    [spawn : ProcessLinuxSpawn]
    [section : i64]
    [mask-shared-writes : bool]) : never
    (unsafe
      (cfg
        windows
        (stdlib.process_runtime.linux-exec-child
          spawn
          section
          mask-shared-writes)
        (begin
          (if (<
            (unsafe
              (linux-child-close
                process-linux-child-syscall-close-exec-read
                spawn.exec-r))
            0)
            (stdlib.process_runtime.linux-child-fail
              spawn.exec-w
              spawn.marker-addr
              process-linux-child-stage-close-exec-read)
            unit)
          ;; A memfd stdin has no write end; a pipe stdin closes its writer.
          (if (>= spawn.stdin-r 0)
            (begin
              (if (and
                (>= spawn.stdin-w 0)
                (<
                  (unsafe
                    (linux-child-close
                      process-linux-child-syscall-close-stdin-write
                      spawn.stdin-w))
                  0))
                (stdlib.process_runtime.linux-child-fail
                  spawn.exec-w
                  spawn.marker-addr
                  process-linux-child-stage-close-stdin-write)
                unit)
              (if (<
                (unsafe
                  (linux-child-dup2-retry
                    process-linux-child-syscall-dup-stdin
                    spawn.stdin-r
                    0
                    true))
                0)
                (stdlib.process_runtime.linux-child-fail
                  spawn.exec-w
                  spawn.marker-addr
                  process-linux-child-stage-dup-stdin)
                (cond
                  [(= spawn.stdin-r 0) unit]
                  [(<
                      (unsafe
                        (linux-child-close
                          process-linux-child-syscall-close-stdin-read
                          spawn.stdin-r))
                      0)
                    (stdlib.process_runtime.linux-child-fail
                      spawn.exec-w
                      spawn.marker-addr
                      process-linux-child-stage-close-stdin-read)]
                  [else unit])))
            unit)
          (let
            ;; When stderr's source is descriptor 1, preserve it in descriptor
            ;; 2 before installing stdout. This occurs when caller standard
            ;; descriptors are closed and the memfds reuse their numbers.
            [stderr-first : bool
              (and (= spawn.stderr-fd 1) (not (= spawn.stdout-fd 1)))]
            (if stderr-first
              (if (<
                (unsafe
                  (linux-child-dup2-retry
                    process-linux-child-syscall-dup-stderr
                    spawn.stderr-fd
                    2
                    true))
                0)
                (stdlib.process_runtime.linux-child-fail
                  spawn.exec-w
                  spawn.marker-addr
                  process-linux-child-stage-dup-stderr)
                unit)
              unit)
            (if (<
              (unsafe
                (linux-child-dup2-retry
                  process-linux-child-syscall-dup-stdout
                  spawn.stdout-fd
                  1
                  true))
              0)
              (stdlib.process_runtime.linux-child-fail
                spawn.exec-w
                spawn.marker-addr
                process-linux-child-stage-dup-stdout)
              unit)
            (if stderr-first
              unit
              (if (<
                (unsafe
                  (linux-child-dup2-retry
                    process-linux-child-syscall-dup-stderr
                    spawn.stderr-fd
                    2
                    true))
                0)
                (stdlib.process_runtime.linux-child-fail
                  spawn.exec-w
                  spawn.marker-addr
                  process-linux-child-stage-dup-stderr)
                unit)))
          (if (or (= spawn.stdout-fd 1) (= spawn.stdout-fd 2))
            unit
            (if (<
              (unsafe
                (linux-child-close
                  process-linux-child-syscall-close-stdout
                  spawn.stdout-fd))
              0)
              (stdlib.process_runtime.linux-child-fail
                spawn.exec-w
                spawn.marker-addr
                process-linux-child-stage-close-stdout)
              unit))
          (if (or (= spawn.stderr-fd 1) (= spawn.stderr-fd 2))
            unit
            (if (<
              (unsafe
                (linux-child-close
                  process-linux-child-syscall-close-stderr
                  spawn.stderr-fd))
              0)
              (stdlib.process_runtime.linux-child-fail
                spawn.exec-w
                spawn.marker-addr
                process-linux-child-stage-close-stderr)
              unit))
          (if (not (= spawn.cwd-addr 0))
            (if (<
              (unsafe
                (linux-child-chdir-retry spawn.cwd-addr true))
              0)
              (stdlib.process_runtime.linux-child-fail
                spawn.exec-w
                spawn.marker-addr
                process-linux-child-stage-chdir)
              unit)
            unit)
          ;; Linux vfork does not share fs_struct. Read the inherited umask
          ;; while masking all permissions (0777), then add only 0022.
          (when
            mask-shared-writes
            (let
              [previous : i64
                (unsafe
                  (syscall 95 511))]
              (when
                (or
                  (< previous 0)
                  (<
                    (unsafe
                      (syscall 95 (bit-or previous 18)))
                    0))
                (stdlib.process_runtime.linux-child-fail
                  spawn.exec-w
                  spawn.marker-addr
                  process-linux-child-stage-umask))))
          (let
            [writer : i64 spawn.exec-w]
            (when
              (>= section 0)
              ;; Only stdio and the result section survive exec. The error
              ;; writer remains available until success, when CLOEXEC closes it.
              (when
                (= writer 3)
                (let
                  [copy : i64 (syscall 72 writer 1030 4)]
                  (when
                    (< copy 0)
                    (linux-child-fail
                      writer
                      spawn.marker-addr
                      process-linux-child-stage-exec))
                  (set! writer copy)))
              (when
                (<
                  (if (= section 3)
                    (syscall 72 section 2 0)
                    (syscall 292 section 3 0))
                  0)
                (linux-child-fail
                  writer
                  spawn.marker-addr
                  process-linux-child-stage-exec)))
            (linux-child-execve
              spawn.exec-addr
              spawn.argv-addr
              spawn.envp-addr
              spawn.image-fd
              spawn.image-path-addr)
            (linux-child-fail
              writer
              spawn.marker-addr
              process-linux-child-stage-exec)))))))

;: Child path after vfork: wire configured stdin and stdout before execve.
(unsafe
  (define (linux-exec-child-inherit [spawn : ProcessLinuxInheritedSpawn]) : never
    (unsafe
      (cfg
        windows
        (stdlib.process_runtime.linux-exec-child-inherit spawn)
        (begin
          (if (<
            (unsafe
              (linux-child-close
                process-linux-child-syscall-close-exec-read
                spawn.exec-r))
            0)
            (stdlib.process_runtime.linux-child-fail
              spawn.exec-w
              spawn.marker-addr
              process-linux-child-stage-close-exec-read)
            unit)
          (if (>= spawn.stdin-w 0)
            (begin
              (if (<
                (unsafe
                  (linux-child-close
                    process-linux-child-syscall-close-stdin-write
                    spawn.stdin-w))
                0)
                (stdlib.process_runtime.linux-child-fail
                  spawn.exec-w
                  spawn.marker-addr
                  process-linux-child-stage-close-stdin-write)
                unit)
              (if (<
                (unsafe
                  (linux-child-dup2-retry
                    process-linux-child-syscall-dup-stdin
                    spawn.stdin-r
                    0
                    true))
                0)
                (stdlib.process_runtime.linux-child-fail
                  spawn.exec-w
                  spawn.marker-addr
                  process-linux-child-stage-dup-stdin)
                (cond
                  [(= spawn.stdin-r 0) unit]
                  [(<
                      (unsafe
                        (linux-child-close
                          process-linux-child-syscall-close-stdin-read
                          spawn.stdin-r))
                      0)
                    (stdlib.process_runtime.linux-child-fail
                      spawn.exec-w
                      spawn.marker-addr
                      process-linux-child-stage-close-stdin-read)]
                  [else unit])))
            unit)
          (when
            (and
              spawn.stdout-to-stderr
              (<
                (linux-child-dup2-retry
                  process-linux-child-syscall-dup-stdout
                  2
                  1
                  true)
                0))
            (linux-child-fail
              spawn.exec-w
              spawn.marker-addr
              process-linux-child-stage-dup-stdout))
          (if (not (= spawn.cwd-addr 0))
            (if (<
              (unsafe
                (linux-child-chdir-retry spawn.cwd-addr true))
              0)
              (stdlib.process_runtime.linux-child-fail
                spawn.exec-w
                spawn.marker-addr
                process-linux-child-stage-chdir)
              unit)
            unit)
          (unsafe
            (linux-child-execve
              spawn.exec-addr
              spawn.argv-addr
              spawn.envp-addr
              -1
              0))
          (stdlib.process_runtime.linux-child-fail
            spawn.exec-w
            spawn.marker-addr
            process-linux-child-stage-exec))))))

;: Decode one exact eight-byte child failure record, returning zero when the
;: magic, reserved bytes, or stage byte is malformed.
(define (linux-exec-record-stage [buf : (& buf (__tl_dyn-array u8))]) : i64
  (if (and
    (= (array-length buf) 9)
    (= (cast (array-ref buf 0) : i64) 84)
    (= (cast (array-ref buf 1) : i64) 76)
    (= (cast (array-ref buf 2) : i64) 88)
    (= (cast (array-ref buf 3) : i64) 33)
    (= (cast (array-ref buf 5) : i64) 48)
    (= (cast (array-ref buf 6) : i64) 48)
    (= (cast (array-ref buf 7) : i64) 48))
    (let
      [stage-byte : i64 (cast (array-ref buf 4) : i64)]
      (if (and (>= stage-byte 49) (<= stage-byte 57))
        (- stage-byte 48)
        (cond
          [(= stage-byte 65) 10]
          [(= stage-byte 66) process-linux-child-stage-containment]
          [(= stage-byte 67) process-linux-child-stage-umask]
          [else 0])))
    0))

;: Read the close-on-exec channel to exact EOF. Clean EOF before any byte proves
;: successful exec; one exact record proves child failure; every read error,
;: partial EOF, malformed record, or trailing byte is protocol failure.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-read-exec-status [exec-r : i64]) : ProcessLinuxExecOutcome
    (cfg
      windows
      (ProcessLinuxExecOutcome (ProcessLinuxExecChannelFailed -38) 0)
      (unsafe
        (let
          [buf : (__tl_dyn-array u8) (__tl_make-array u8 9)]
          [offset : i64 0]
          [done : bool false]
          [failed-result : i64 0]
          [status : ProcessLinuxExecStatus (ProcessLinuxExecSucceeded)]
          (while (not done)
            (let
              [requested : i64
                (if (< offset 8)
                  (- 8 offset)
                  1)]
              [count : i64
                (unsafe
                  (stdlib.process_runtime.linux-raw-exec-read
                    exec-r
                    (+ (stdlib.process_runtime.array-u8-addr (& buf)) offset)
                    requested))]
              (cond
                [(= count -4) unit]
                [(< count 0)
                  (set! failed-result count)
                  (set! done true)]
                [(= count 0) (set! done true)]
                [(> count requested)
                  (set! failed-result -71)
                  (set! done true)]
                [(>= offset 8)
                  (set! offset (+ offset count))
                  (set! failed-result -71)
                  (set! done true)]
                [else (set! offset (+ offset count))])))
          (set!
            status
            (cond
              [(< failed-result 0)
                (ProcessLinuxExecChannelFailed failed-result)]
              [(= offset 0) (ProcessLinuxExecSucceeded)]
              [(= offset 8)
                (let
                  [stage : i64 (linux-exec-record-stage (& buf))]
                  (if (> stage 0)
                    (ProcessLinuxExecChildFailed stage)
                    (ProcessLinuxExecChannelFailed -71)))]
              [else (ProcessLinuxExecChannelFailed -71)]))
          (ProcessLinuxExecOutcome
            status
            (stdlib.process_runtime.linux-close-if exec-r)))))))

;: Wait for exactly `pid`, retrying only EINTR. A different positive pid is an
;: impossible result for this wait4 invocation and is treated as protocol error.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-wait-retry [pid : i64] [status-address : i64] [options : i64]) : i64
    (cfg
      windows
      -38
      (unsafe
        (let
          [result : i64 -4]
          (while (= result -4)
            (set!
              result
              (stdlib.process_runtime.linux-raw-wait pid status-address options)))
          (if (and (>= result 0) (not (= result pid)))
            -71
            result))))))

;: Seek one capture descriptor, retrying only EINTR.
(unsafe
  (define (linux-capture-seek-retry [fd : i64] [offset : i64] [whence : i64]) : i64
    (let
      [result : i64 -4]
      (while (= result -4)
        (set!
          result
          (unsafe
            (stdlib.process_runtime.linux-raw-capture-seek fd offset whence))))
      result)))

;: Preserve the native Windows status as a negative code in the raw adapters.
(cfg
  windows
  (define (windows-capture-error) : i64
    (let
      [code : i64 (cast (cast (io.io-win-get-last-error) : u32) : i64)]
      (if (= code 0)
        -1
        (neg code)))))

(cfg
  windows
  (unsafe
    (extern (win-get-file-size-ex [file : i64] [size : (MutPtr i64)]) : i32 (:symbol "GetFileSizeEx"))))

;: Observe a live capture's length without changing the file offset shared
;: with the child. Return a nonnegative byte count or a negative native error.
(unsafe
  (define (capture-size [file : i64]) : i64
    (unsafe
      (cfg
        windows
        (let
          [size : i64 -1]
          (cond
            [(or
                (cfg process-windows-test-hooks (windows-test-take 33) false)
                (= (win-get-file-size-ex file (ptr-addr-of size)) 0))
              (windows-capture-error)]
            [(< size 0) -534]
            ; ERROR_ARITHMETIC_OVERFLOW
            [else size]))
        (let
          ;; Linux x86-64 fstat writes a 144-byte struct with st_size at byte 48.
          [stat : (Array i64 18) (make-array i64 18)]
          [address : i64 (cast (ptr->int (ptr-addr-of stat)) : i64)]
          [status : i64 -4]
          (while (= status -4)
            (let
              [injected : i64
                (linux-injected-result process-linux-syscall-capture-size)]
              (set!
                status
                (if (= injected process-linux-no-injection)
                  (syscall 5 file address)
                  injected))))
          (cond
            [(< status 0) status]
            [(< (array-ref stat 6) 0) -75]
            ; EOVERFLOW
            [else (array-ref stat 6)]))))))

;: Sample both native capture handles without seeking or reading either.
(unsafe
  (define (capture-sizes [stdout : i64] [stderr : i64]) : ProcessCaptureSizesResult
    (unsafe
      (let
        [stdout-bytes : i64 (capture-size stdout)]
        (when
          (< stdout-bytes 0)
          (return (CaptureSizeFailed (CaptureStdout) stdout-bytes)))
        (let
          [stderr-bytes : i64 (capture-size stderr)]
          (if (< stderr-bytes 0)
            (CaptureSizeFailed (CaptureStderr) stderr-bytes)
            (CaptureSizesOk (ProcessCaptureSizes stdout-bytes stderr-bytes))))))))

;: Keep raw capture handles behind the issued child's lease, even for a size
;: sample that neither waits for nor consumes the child.
(unsafe
  (define (process-runtime-capture-sizes [authority : (&mut (Box i64))]) : ProcessRuntimeCaptureSizesResult
    (unsafe
      (let
        [claim : ProcessRuntimeChildClaim
          (process-runtime-child-lease authority)]
        (unless
          claim.ok
          (return
            (ProcessRuntimeCaptureSizesErr
              (ProcessRuntimeCaptureProcessFailed
                (ProcessRuntimeWaitFailed
                  "process: invalid or consumed child capability")))))
        (unless
          (capture-bounded? (& claim))
          (process-runtime-child-release (& claim) authority false)
          (return
            (ProcessRuntimeCaptureSizesErr
              (ProcessRuntimeCaptureProcessFailed
                (ProcessRuntimeInvalidCommand
                  "process: child was started without capture limits")))))
        (let
          [sizes : ProcessCaptureSizesResult
            (capture-sizes claim.stdout-handle claim.stderr-handle)]
          (process-runtime-child-release (& claim) authority false)
          (match sizes
            [(CaptureSizesOk value) (ProcessRuntimeCaptureSizesReady value)]
            [(CaptureSizeFailed stream code)
              (ProcessRuntimeCaptureSizesErr
                (ProcessRuntimeCaptureObservationFailed stream code))]))))))

(unsafe
  (define (capture-seek [file : i64] [whence : i64]) : i64
    (unsafe
      (cfg
        windows
        (let
          [position : i64 0]
          [out : (MutPtr i64) (ptr-addr-of position)]
          [ok : i32
            (if (cfg
              process-windows-test-hooks
              (or
                (and (= whence 2) (windows-test-take 20))
                (and (= whence 0) (windows-test-take 21)))
              false)
              0
              (win-set-file-pointer-ex file 0 out (cast whence : i32)))]
          (if (= ok 0)
            (windows-capture-error)
            position))
        (linux-capture-seek-retry file 0 whence)))))

(unsafe
  (define (capture-read-chunk
    [file : i64]
    [dest : (MutPtr u8)]
    [requested : i64]) : i64
    (unsafe
      (cfg
        windows
        (let
          [count : i32 0]
          (cfg
            process-windows-test-hooks
            (begin
              (when (windows-test-take 22) (return (windows-capture-error)))
              (when (windows-test-take 23) (return 0))))
          (if (=
            (win-read-file
              file
              dest
              (cast requested : i32)
              (ptr-addr-of count)
              0)
            0)
            (windows-capture-error)
            (cast (cast count : u32) : i64)))
        (let
          [address : i64 (cast (ptr->int dest) : i64)]
          [count : i64 -4]
          (while (= count -4)
            (set! count (linux-raw-capture-read file address requested)))
          count)))))

;: Fill exactly the allocated prefix. The legacy Linux reader can assemble
;: the whole result across positive short reads, as before.
(unsafe
  (define (capture-read-exact
    [file : i64]
    [buf : (&mut (__tl_dyn-array u8))]
    [bounded : bool]) : ProcessCaptureReadStatus
    (unsafe
      (let
        [length : i64 (array-length buf)]
        [offset : i64 0]
        (while (< offset length)
          (let
            [remaining : i64 (- length offset)]
            ;; Limit each Windows ReadFile request, including unbounded output.
            [requested : i64
              (if (and (cfg windows true bounded) (> remaining 1048576))
                1048576
                remaining)]
            [count : i64
              (capture-read-chunk
                file
                (ptr-offset
                  (ptr-cast (__tl_array-data (deref buf)) : (MutPtr u8))
                  offset)
                requested)]
            (cond
              [(< count 0)
                (return (CaptureReadIncomplete (CaptureReadFailed count)))]
              [(> count requested)
                (return
                  (CaptureReadIncomplete
                    (CaptureInvalidReadCount requested count)))]
              [(or (= count 0) (and bounded (< count requested)))
                (return
                  (CaptureReadIncomplete (CaptureShortRead requested count)))]
              [else (set! offset (+ offset count))])))
        (CaptureReadComplete)))))

;: Read the prefix of a completed, exclusively accessed capture file. The
;: caller owns the descriptor or HANDLE and must close it on either outcome.
;: This operation changes the cursor and checks the final cursor and length.
(unsafe
  (define (read-capture-prefix [file : i64] [cap : i64]) : ProcessCapturePrefixResult
    (unsafe
      (when
        (not (capture-cap-valid? cap))
        (return (CapturePrefixFailed (CaptureInvalidCap cap))))
      (let
        [observed : i64 (capture-seek file 2)]
        (when
          (< observed 0)
          (return (CapturePrefixFailed (CaptureSeekFailed observed))))
        (let
          [rewound : i64 (capture-seek file 0)]
          (cond
            [(< rewound 0)
              (return (CapturePrefixFailed (CaptureSeekFailed rewound)))]
            [(!= rewound 0)
              (return (CapturePrefixFailed (CapturePositionChanged 0 rewound)))]
            [else unit]))
        (let
          [retained : i64
            (if (< observed cap)
              observed
              cap)]
          [buf : (__tl_dyn-array u8)
            (if (= retained 0)
              (__tl_make-array u8 0)
              (__tl_make-array u8 retained))]
          (match (capture-read-exact file (&mut buf) true)
            [(CaptureReadIncomplete error) (return (CapturePrefixFailed error))]
            [(CaptureReadComplete) unit])
          (let
            [position : i64 (capture-seek file 1)]
            (cond
              [(< position 0)
                (return (CapturePrefixFailed (CaptureSeekFailed position)))]
              [(!= position retained)
                (return
                  (CapturePrefixFailed
                    (CapturePositionChanged retained position)))]
              [else unit]))
          (let
            [final-size : i64 (capture-seek file 2)]
            (cond
              [(< final-size 0)
                (CapturePrefixFailed (CaptureSeekFailed final-size))]
              [(!= final-size observed)
                (CapturePrefixFailed (CaptureSizeChanged observed final-size))]
              [else
                (CapturePrefixOk
                  (ProcessCapturePrefix
                    (byte_buf.from-array buf)
                    observed
                    retained
                    (> observed cap)))])))))))

;: Read independently limited prefixes from a quiescent pair of captures.
;: A failure on either stream prevents publication of the entire snapshot.
(unsafe
  (define (read-capture-prefixes
    [stdout : i64]
    [stderr : i64]
    [stdout-cap : i64]
    [stderr-cap : i64]) : ProcessCapturePrefixesResult
    (unsafe
      (unless
        (capture-cap-valid? stderr-cap)
        (return
          (CaptureStreamReadFailed
            (CaptureStderr)
            (CaptureInvalidCap stderr-cap))))
      (match (read-capture-prefix stdout stdout-cap)
        [(CapturePrefixFailed error)
          (CaptureStreamReadFailed (CaptureStdout) error)]
        [(CapturePrefixOk out)
          (match (read-capture-prefix stderr stderr-cap)
            [(CapturePrefixFailed error)
              (CaptureStreamReadFailed (CaptureStderr) error)]
            [(CapturePrefixOk err)
              (CapturePrefixesOk (ProcessCapturePrefixes out err))])]))))

;: Only invoke this after the contained finalizer has confirmed quiescence.
;: A live crossing still classifies as OutputLimit if the final length has
;: since changed. The stream fields report the exact final snapshot.
(unsafe
  (define (read-bounded-child-output
    [claim : (& ProcessRuntimeChildClaim)]
    [status : i64]
    [limit-observed? : bool]) : ProcessRuntimeCaptureWaitResult
    (unsafe
      (match (read-capture-prefixes
        claim.stdout-handle
        claim.stderr-handle
        (capture-stdout-cap claim)
        (capture-stderr-cap claim))
        [(CaptureStreamReadFailed stream error)
          (ProcessRuntimeCaptureWaitErr
            (ProcessRuntimeCaptureReadbackFailed stream error))]
        [(CapturePrefixesOk prefixes)
          (let
            [limit? : bool
              (or
                limit-observed?
                prefixes.stdout.exceeded
                prefixes.stderr.exceeded)]
            [output : ProcessRuntimeCapturedOutput
              (ProcessRuntimeCapturedOutput
                status
                prefixes.stdout
                prefixes.stderr)]
            (if limit?
              (ProcessRuntimeCaptureOutputLimit output)
              (ProcessRuntimeCaptureReady output)))]))))

;: Preserve the unbounded Linux output path and its errno-style diagnostics.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-read-capture [fd : i64]) : ProcessLinuxCaptureResult
    (cfg
      windows
      (ProcessLinuxCaptureFailed -38)
      (unsafe
        (let
          [end : i64 (linux-capture-seek-retry fd 0 2)]
          (when (< end 0) (return (ProcessLinuxCaptureFailed end)))
          (let
            [rewound : i64 (linux-capture-seek-retry fd 0 0)]
            (cond
              [(< rewound 0) (return (ProcessLinuxCaptureFailed rewound))]
              [(!= rewound 0) (return (ProcessLinuxCaptureFailed -71))]
              [else unit]))
          (let
            [buf : (__tl_dyn-array u8) (__tl_make-array u8 end)]
            (match (capture-read-exact fd (&mut buf) false)
              [(CaptureReadComplete)
                (ProcessLinuxCaptureOk (byte_buf.from-array buf))]
              [(CaptureReadIncomplete (CaptureReadFailed code))
                (ProcessLinuxCaptureFailed code)]
              [(CaptureReadIncomplete _) (ProcessLinuxCaptureFailed -71)])))))))

;: Fold an exact exec-channel outcome into the bounded failure state. The
;: returned flag is true only when close-on-exec EOF proved successful exec.
(define (linux-record-exec-outcome
  [outcome : ProcessLinuxExecOutcome]
  [failure : ProcessLinuxFailure]) : ProcessLinuxFailure
  (let
    [close-result : i64 outcome.close-result]
    (set!
      failure
      (match outcome.status
        [(ProcessLinuxExecSucceeded) failure]
        [(ProcessLinuxExecChildFailed stage)
          (linux-failure-add-primary
            failure
            (if (= stage process-linux-child-stage-exec)
              process-linux-operation-exec
              process-linux-operation-child-setup)
            (- 0 stage))]
        [(ProcessLinuxExecChannelFailed raw-result)
          (linux-failure-add-primary
            failure
            process-linux-operation-exec-channel
            raw-result)]))
    (linux-record-close failure close-result)))

;: Return true only for the successful close-on-exec outcome.
(define (linux-exec-succeeded? [outcome : (& outcome ProcessLinuxExecOutcome)]) : bool
  (match (& outcome.status)
    [(ProcessLinuxExecSucceeded) true]
    [(ProcessLinuxExecChildFailed _) false]
    [(ProcessLinuxExecChannelFailed _) false]))

;: Parent path for the captured-output runtime: feed stdin, wait for the child,
;: detect `execve` failure, then read the memfd-captured stdout/stderr.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-output-parent [spawn : ProcessLinuxSpawn] [pid : i64]) : ResultProcessRuntimeOutput
    (cfg
      windows
      (stdlib.process_runtime.wait-error)
      (unsafe
        (let
          [failure : ProcessLinuxFailure (linux-failure-none)]
          [statusbuf : (__tl_dyn-array i32) (__tl_make-array i32 1)]
          [waited : i64 -1]
          [exec-succeeded : bool false]
          [stdout-text : String ""]
          [stderr-text : String ""]
          (set!
            failure
            (linux-record-close
              failure
              (stdlib.process_runtime.linux-close-if spawn.exec-w)))
          (set!
            failure
            (stdlib.process_runtime.linux-feed-stdin
              spawn.has-stdin
              spawn.stdin-r
              spawn.stdin-w
              spawn.stdin-data
              spawn.stdin-len
              failure))
          (set!
            waited
            (stdlib.process_runtime.linux-wait-retry
              pid
              (stdlib.process_runtime.array-i32-addr (& statusbuf))
              0))
          (if (< waited 0)
            (begin
              (set!
                failure
                (linux-failure-add failure process-linux-operation-wait waited))
              (set!
                failure
                (linux-record-close
                  failure
                  (stdlib.process_runtime.linux-close-if spawn.exec-r))))
            (let
              [exec-outcome : ProcessLinuxExecOutcome
                (stdlib.process_runtime.linux-read-exec-status spawn.exec-r)]
              (set! exec-succeeded (linux-exec-succeeded? (& exec-outcome)))
              (set! failure (linux-record-exec-outcome exec-outcome failure))))
          (if (and (>= waited 0) exec-succeeded)
            (begin
              (match (stdlib.process_runtime.linux-read-capture spawn.stdout-fd)
                [(ProcessLinuxCaptureOk bytes)
                  (set! stdout-text (byte_buf.to-string bytes))]
                [(ProcessLinuxCaptureFailed raw-result)
                  (set!
                    failure
                    (linux-failure-add-primary
                      failure
                      process-linux-operation-stdout
                      raw-result))])
              (set!
                failure
                (linux-record-close
                  failure
                  (stdlib.process_runtime.linux-close-if spawn.stdout-fd)))
              (match (stdlib.process_runtime.linux-read-capture spawn.stderr-fd)
                [(ProcessLinuxCaptureOk bytes)
                  (set! stderr-text (byte_buf.to-string bytes))]
                [(ProcessLinuxCaptureFailed raw-result)
                  (set!
                    failure
                    (linux-failure-add-primary
                      failure
                      process-linux-operation-stderr
                      raw-result))])
              (set!
                failure
                (linux-record-close
                  failure
                  (stdlib.process_runtime.linux-close-if spawn.stderr-fd))))
            (begin
              (set!
                failure
                (linux-record-close
                  failure
                  (stdlib.process_runtime.linux-close-if spawn.stdout-fd)))
              (set!
                failure
                (linux-record-close
                  failure
                  (stdlib.process_runtime.linux-close-if spawn.stderr-fd)))))
          (if (linux-failure-present? (& failure))
            (linux-failure-output failure)
            (stdlib.process_runtime.output-ok
              (stdlib.process_runtime.decode-status (array-ref statusbuf 0))
              stdout-text
              stderr-text)))))))

;: Parent path for the asynchronous start runtime: release the stdin memfd, detect immediate
;: `execve` failure, otherwise return a child owning the capture descriptors.
(unsafe
  (define (linux-start-parent
    [reservation : (&mut reservation ProcessRuntimeChild)]
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [spawn : ProcessLinuxSpawn]
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [pid : i64]) : ResultProcessRuntimeChild
    (cfg
      windows
      (stdlib.process_runtime.wait-error-child)
      (unsafe
        (let
          [failure : ProcessLinuxFailure (linux-failure-none)]
          [exec-outcome : ProcessLinuxExecOutcome
            (ProcessLinuxExecOutcome (ProcessLinuxExecChannelFailed -71) 0)]
          [exec-succeeded : bool false]
          (set!
            failure
            (linux-record-close
              failure
              (stdlib.process_runtime.linux-close-if spawn.exec-w)))
          ;; The child owns its own copy of the prepared stdin memfd.
          (set!
            failure
            (linux-record-close
              failure
              (stdlib.process_runtime.linux-close-if spawn.stdin-r)))
          (set!
            exec-outcome
            (stdlib.process_runtime.linux-read-exec-status spawn.exec-r))
          (set! exec-succeeded (linux-exec-succeeded? (& exec-outcome)))
          (set! failure (linux-record-exec-outcome exec-outcome failure))
          (if (and exec-succeeded (not (linux-failure-present? (& failure))))
            (stdlib.process_runtime.child-ok
              (&mut reservation)
              pid
              spawn.stdout-fd
              spawn.stderr-fd
              0
              0
              -1)
            (let
              [statusbuf : (__tl_dyn-array i32) (__tl_make-array i32 1)]
              [waited : i64
                (stdlib.process_runtime.linux-wait-retry
                  pid
                  (stdlib.process_runtime.array-i32-addr (& statusbuf))
                  0)]
              (if (< waited 0)
                (set!
                  failure
                  (linux-failure-add
                    failure
                    process-linux-operation-wait
                    waited))
                unit)
              (set!
                failure
                (linux-record-close
                  failure
                  (stdlib.process_runtime.linux-close-if spawn.stdout-fd)))
              (set!
                failure
                (linux-record-close
                  failure
                  (stdlib.process_runtime.linux-close-if spawn.stderr-fd)))
              (linux-failure-child failure))))))))

;: Linux captured-output runtime: prepare, vfork, and dispatch parent/child.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-output [command : ProcessRuntimeCommand]) : ResultProcessRuntimeOutput
    (cfg
      windows
      (stdlib.process_runtime.spawn-error)
      (unsafe
        (let
          [mask-shared-writes : bool command.mask-shared-writes]
          [spawn : ProcessLinuxSpawn
            (unsafe
              (stdlib.process_runtime.linux-prepare command 0 false))]
          (if spawn.failed
            (linux-failure-output
              (stdlib.process_runtime.linux-cleanup-spawn
                spawn
                (linux-failure-add
                  (linux-failure-none)
                  process-linux-operation-spawn
                  spawn.failure-result)))
            (let
              ;; Use vfork so high-RSS selfhost builds can still exec tiny tools
              ;; on memory-constrained runners without copying page tables.
              [vfork-injected : i64 (linux-vfork-injected-result)]
              [pid : i64
                (if (not (= vfork-injected process-linux-no-injection))
                  vfork-injected
                  (unsafe
                    (syscall 58)))]
              (if (< pid 0)
                (linux-failure-output
                  (stdlib.process_runtime.linux-cleanup-spawn
                    spawn
                    (linux-failure-add
                      (linux-failure-none)
                      process-linux-operation-spawn
                      pid)))
                (if (= pid 0)
                  (stdlib.process_runtime.linux-exec-child
                    spawn
                    -1
                    mask-shared-writes)
                  (stdlib.process_runtime.linux-output-parent spawn pid))))))))))

;: Parent path for an inherited-stream child: feed explicit stdin, wait for the
;: child, detect an exec failure, and return only its exit status. Stdout and
;: stderr stay connected to the caller throughout execution.
(unsafe
  (define (linux-inherit-parent
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [spawn : ProcessLinuxInheritedSpawn]
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [pid : i64]) : ResultProcessRuntimeOutput
    (cfg
      windows
      (stdlib.process_runtime.wait-error)
      (unsafe
        (let
          [failure : ProcessLinuxFailure (linux-failure-none)]
          [statusbuf : (__tl_dyn-array i32) (__tl_make-array i32 1)]
          [waited : i64 -1]
          [exec-succeeded : bool false]
          (set!
            failure
            (linux-record-close
              failure
              (stdlib.process_runtime.linux-close-if spawn.exec-w)))
          (set!
            failure
            (stdlib.process_runtime.linux-feed-stdin
              spawn.has-stdin
              spawn.stdin-r
              spawn.stdin-w
              spawn.stdin-data
              spawn.stdin-len
              failure))
          (set!
            waited
            (stdlib.process_runtime.linux-wait-retry
              pid
              (stdlib.process_runtime.array-i32-addr (& statusbuf))
              0))
          (if (< waited 0)
            (begin
              (set!
                failure
                (linux-failure-add failure process-linux-operation-wait waited))
              (set!
                failure
                (linux-record-close
                  failure
                  (stdlib.process_runtime.linux-close-if spawn.exec-r))))
            (let
              [exec-outcome : ProcessLinuxExecOutcome
                (stdlib.process_runtime.linux-read-exec-status spawn.exec-r)]
              (set! exec-succeeded (linux-exec-succeeded? (& exec-outcome)))
              (set! failure (linux-record-exec-outcome exec-outcome failure))))
          (if (linux-failure-present? (& failure))
            (linux-failure-output failure)
            (if exec-succeeded
              (stdlib.process_runtime.output-ok
                (stdlib.process_runtime.decode-status (array-ref statusbuf 0))
                ""
                "")
              (linux-failure-output
                (linux-failure-add
                  failure
                  process-linux-operation-exec-channel
                  -71)))))))))

;: Linux inherited-stream runtime: prepare without output capture, vfork, and
;: keep child stdout/stderr attached to the caller until it exits.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-inherit [command : ProcessRuntimeCommand]) : ResultProcessRuntimeOutput
    (cfg
      windows
      (stdlib.process_runtime.spawn-error)
      (unsafe
        (let
          [spawn : ProcessLinuxInheritedSpawn
            (unsafe
              (stdlib.process_runtime.linux-prepare-inherit command))]
          (if spawn.failed
            (linux-failure-output
              (stdlib.process_runtime.linux-cleanup-inherited-spawn
                spawn
                (linux-failure-add
                  (linux-failure-none)
                  process-linux-operation-spawn
                  spawn.failure-result)))
            (let
              [vfork-injected : i64 (linux-vfork-injected-result)]
              [pid : i64
                (if (not (= vfork-injected process-linux-no-injection))
                  vfork-injected
                  (unsafe
                    (syscall 58)))]
              (if (< pid 0)
                (linux-failure-output
                  (stdlib.process_runtime.linux-cleanup-inherited-spawn
                    spawn
                    (linux-failure-add
                      (linux-failure-none)
                      process-linux-operation-spawn
                      pid)))
                (if (= pid 0)
                  (stdlib.process_runtime.linux-exec-child-inherit spawn)
                  (stdlib.process_runtime.linux-inherit-parent spawn pid))))))))))

;: A live PID stays reserved until this runtime reaps it. In particular,
;: inherited SIG_IGN or SA_NOCLDWAIT would allow kernel autoreaping.
;: Foreign code sharing this process must leave owned children waitable.
(cfg
  (not windows)
  (unsafe
    (define (linux-children-waitable?) : bool
      (let
        [action : (Array i64 4) (make-array i64 4)]
        (unsafe
          (and
            (=
              (syscall
                13
                17
                0
                (cast (ptr->int (__tl_array-data action)) : i64)
                8)
              0)
            (!= (array-ref action 0) 1)
            (= (bit-and (array-ref action 1) 2) 0)))))))

;: Linux asynchronous start runtime: prepare, vfork, and dispatch parent/child.
(unsafe
  (define (linux-start-reserved
    [reservation : (&mut reservation ProcessRuntimeChild)]
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [command : ProcessRuntimeCommand]) : ResultProcessRuntimeChild
    (cfg
      windows
      (stdlib.process_runtime.spawn-error-child)
      (unsafe
        (unless
          (linux-children-waitable?)
          (return
            (child-spawn-failed
              "process: asynchronous children require waitable SIGCHLD")))
        (let
          [spawn : ProcessLinuxSpawn
            (unsafe
              (stdlib.process_runtime.linux-prepare command 0 true))]
          (if spawn.failed
            (linux-failure-child
              (stdlib.process_runtime.linux-cleanup-spawn
                spawn
                (linux-failure-add
                  (linux-failure-none)
                  process-linux-operation-spawn
                  spawn.failure-result)))
            (let
              ;; Use vfork so high-RSS selfhost builds can still exec tiny tools
              ;; on memory-constrained runners without copying page tables.
              [vfork-injected : i64 (linux-vfork-injected-result)]
              [pid : i64
                (if (not (= vfork-injected process-linux-no-injection))
                  vfork-injected
                  (unsafe
                    (syscall 58)))]
              (if (< pid 0)
                (linux-failure-child
                  (stdlib.process_runtime.linux-cleanup-spawn
                    spawn
                    (linux-failure-add
                      (linux-failure-none)
                      process-linux-operation-spawn
                      pid)))
                (if (= pid 0)
                  (stdlib.process_runtime.linux-exec-child spawn -1 false)
                  (stdlib.process_runtime.linux-start-parent
                    (&mut reservation)
                    spawn
                    pid))))))))))

;: __WCLONE selects supervisors started with exit signal zero.
(define process-linux-wait-clone : i64
  0x80000000)

;; A contained launch has a private session and subreaper. The supervisor
;; inherits no live registry ownership and uses only stack data and syscalls
;; after clone. Its exit signal is zero, so ordinary waits and SIGCHLD
;; dispositions in the launching process do not consume its exit record.
(cfg
  (not windows)
  (unsafe
    (define (linux-contained-send [fd : i64] [value : i64]) : i64
      (unsafe
        (let
          [word : i64 value]
          [address : i64 (cast (ptr->int (ptr-addr-of word)) : i64)]
          [sent : i64 -4]
          (while (= sent -4)
            (set! sent (syscall 44 fd address 8 0x4040 0 0)))
          sent)))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-read-word [fd : i64] [flags : i64]) : i64
      (unsafe
        (let
          [word : i64 0]
          [address : i64 (cast (ptr->int (ptr-addr-of word)) : i64)]
          ;; MSG_TRUNC exposes an oversized packet. A final acknowledgement
          ;; must already be queued when the supervisor has been reaped.
          [received : i64 -4]
          (while (= received -4)
            (set! received (syscall 45 fd address 8 flags 0 0)))
          (cond [(= received 8) word] [(< received 0) received] [else -71]))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-receive [fd : i64] [nonblocking? : bool]) : i64
      (unsafe
        (linux-contained-read-word
          fd
          (if nonblocking?
            0x60
            0x20))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-close-foreign
      [spawn : (& ProcessLinuxSpawn)]
      [control : i64]
      [owner-pidfd : i64]
      [section : i64]) : i64
      (unsafe
        (let
          [keep : (Array i64 10)
            (array
              control
              owner-pidfd
              section
              spawn.stdin-r
              spawn.stdin-w
              spawn.stdout-fd
              spawn.stderr-fd
              spawn.exec-r
              spawn.exec-w
              spawn.image-fd)]
          [first : i64 3]
          (while true
            (let
              [next : i64 0x100000000]
              (for [fd (& keep)]
                (let
                  [value : i64 (deref fd)]
                  (when (and (>= value first) (< value next)) (set! next value))))
              (when
                (< first next)
                (let
                  [closed : i64 (syscall 436 first (- next 1) 0)]
                  (when (< closed 0) (return closed))))
              (when (= next 0x100000000) (return 0))
              (set! first (+ next 1))))
          0)))))

;: Observe the exact leader without releasing its PID. Only this supervisor
;: can reap it. A live or waitable leader pins the process group identity.
(cfg
  (not windows)
  (unsafe
    (define (linux-contained-observe [leader : i64]) : i64
      (unsafe
        (let
          [info : (Array i32 32) (make-array i32 32)]
          [address : i64 (cast (ptr->int (__tl_array-data info)) : i64)]
          [observed : i64 -4]
          (while (= observed -4)
            ;; P_PID, WEXITED | WNOWAIT | WNOHANG.
            (set! observed (syscall 247 1 leader address 0x1000005 0)))
          (cond
            [(< observed 0) observed]
            [(= (array-ref info 4) 0) 0]
            [(and
                (= (cast (array-ref info 4) : i64) leader)
                (>= (array-ref info 2) 1)
                (<= (array-ref info 2) 3))
              1]
            [else -71]))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-wait4 [pid : i64] [address : i64] [flags : i64]) : i64
      (unsafe
        (let
          [waited : i64 -4]
          (while (= waited -4)
            (set! waited (syscall 61 pid address flags 0)))
          waited)))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-now) : i64
      (unsafe
        (let
          [clock : (Array i64 2) (make-array i64 2)]
          [result : i64
            (syscall 228 1 (cast (ptr->int (__tl_array-data clock)) : i64))]
          (if (< result 0)
            result
            (+ (* (array-ref clock 0) 1000) (/ (array-ref clock 1) 1000000))))))))

(cfg
  (not windows)
  (define process-linux-draining : i64
    256))

;: A rejected force against a live leader leaves ordinary waits passive.
;: A rejection after leader exit requires a fresh request on the next wait.
(cfg
  (not windows)
  (define process-linux-rejected-terminal : i64
    4096))
(cfg
  (not windows)
  (define process-linux-rejected-live : i64
    8192))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-kill-group [leader : i64]) : i64
      (unsafe
        (let
          [injected : i64 (linux-injected-result process-linux-syscall-kill)]
          (if (= injected process-linux-no-injection)
            (syscall 62 (neg leader) 9)
            injected))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-close-writer [writer : (&mut i64)]) : unit
      (unsafe
        (when
          (>= (deref writer) 0)
          (let
            [_result : i64 (syscall 3 (deref writer))]
            unit)
          (set! (deref writer) -1))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-await-retry
      [leader : i64]
      [control : i64]
      [owner-pidfd : i64]
      [observed : i64]) : bool
      (unsafe
        (let
          [events : (Array i64 2)
            (array
              (bit-or control 0x100000000)
              (bit-or owner-pidfd 0x100000000))]
          [address : i64 (cast (ptr->int (__tl_array-data events)) : i64)]
          (while true
            (let
              [polled : i64
                (syscall
                  7
                  address
                  2
                  (if (= observed 0)
                    10
                    -1))]
              (cond
                [(= polled -4) unit]
                [(= polled 0)
                  (when (!= (linux-contained-observe leader) 0) (return false))]
                [else
                  (return
                    (or
                      (< polled 0)
                      (!= (linux-contained-receive control true) 1)))])))
          false)))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-reap-all
      [leader : i64]
      [control : i64]
      [writer : (&mut i64)]) : i64
      (unsafe
        (linux-contained-close-writer writer)
        ;; Stop accepting retries before publishing the drain marker. Discard
        ;; a racing request so close cannot reset the final status packet.
        (let
          [_shutdown : i64 (syscall 48 control 0)]
          (while (= (linux-contained-receive control true) 1)
            unit))
        ;; A readable control socket starts the caller's drain budget.
        (linux-contained-send control process-linux-draining)
        (let
          [status : i32 0]
          [address : i64 (cast (ptr->int (ptr-addr-of status)) : i64)]
          [exit-status : i64 -71]
          (while true
            ;; __WALL. Adoption precedes a parent's wait event.
            (let
              [waited : i64 (linux-contained-wait4 -1 address 0x40000000)]
              (cond
                [(= waited -10) (return exit-status)]
                [(< waited 0) (return waited)]
                [(and (= waited leader) (linux-terminal-status? status))
                  (set! exit-status (decode-status status))]
                [else unit])))
          exit-status)))))

;: Kill while the observed leader still pins the group. Drain all reparented
;: descendants, including clone children, until the kernel reports ECHILD.
(cfg
  (not windows)
  (unsafe
    (define (linux-contained-drain
      [leader : i64]
      [control : i64]
      [owner-pidfd : i64]
      [writer : (&mut i64)]
      [wait-first? : bool]) : i64
      (unsafe
        (let
          [observed : i64 (linux-contained-observe leader)]
          (when
            (< observed 0)
            (linux-contained-close-writer writer)
            (return observed))
          (let
            [disconnected? : bool
              (if wait-first?
                (linux-contained-await-retry
                  leader
                  control
                  owner-pidfd
                  observed)
                false)]
            (while true
              (let
                [killed : i64 (linux-contained-kill-group leader)]
                ;; ESRCH still requires reaping to ECHILD. After disconnect a
                ;; persistent denial falls back to blocking adoption and wait.
                (when (or (>= killed 0) (= killed -3) disconnected?) (break))
                (set! observed (linux-contained-observe leader))
                (when
                  (< observed 0)
                  (linux-contained-close-writer writer)
                  (return observed))
                (linux-contained-send
                  control
                  (-
                    (if (= observed 0)
                      process-linux-rejected-live
                      process-linux-rejected-terminal)
                    killed))
                (set!
                  disconnected?
                  (linux-contained-await-retry
                    leader
                    control
                    owner-pidfd
                    observed)))))
          (linux-contained-reap-all leader control writer))))))

;: Watch the control socket and the waitable leader while pumping stdin.
;: The writer is nonblocking and kept out of the launching process.
(cfg
  (not windows)
  (unsafe
    (define (linux-contained-supervise
      [spawn : (& ProcessLinuxSpawn)]
      [leader : i64]
      [control : i64]
      [owner-pidfd : i64]) : i64
      (unsafe
        (let
          ;; Linux pollfd: signed descriptor and POLLIN in the low 48 bits.
          ;; The owner process's pidfd also wakes on a crash even if
          ;; an unrelated fork temporarily holds a copy of the socket peer.
          [event : (Array i64 2)
            (array
              (bit-or control 0x100000000)
              (bit-or owner-pidfd 0x100000000))]
          [address : i64 (cast (ptr->int (__tl_array-data event)) : i64)]
          [writer : i64 spawn.stdin-w]
          [offset : i64 0]
          [delay : i64 0]
          [failure : i64 0]
          [killed? : bool false]
          [wait-first? : bool false]
          (while true
            (let
              [observed : i64 (linux-contained-observe leader)]
              (when (!= observed 0) (break))
              (let
                [polled : i64 (syscall 7 address 2 delay)]
                (when
                  (> polled 0)
                  (let
                    [word : i64 (linux-contained-receive control true)]
                    (if (= word 1)
                      (let
                        [killed : i64 (linux-contained-kill-group leader)]
                        (cond
                          [(or (>= killed 0) (= killed -3))
                            (set! killed? true)
                            (break)]
                          [else
                            (let
                              [after : i64 (linux-contained-observe leader)]
                              (when
                                (< after 0)
                                (linux-contained-close-writer (&mut writer))
                                (return after))
                              (linux-contained-send
                                control
                                (-
                                  (if (= after 0)
                                    process-linux-rejected-live
                                    process-linux-rejected-terminal)
                                  killed))
                              (when
                                (!= after 0)
                                (set! wait-first? true)
                                (break)))]))
                      (break))))
                (when (= polled -4) (continue))
                (when (< polled 0) (set! failure polled) (break))))
            (set! delay 5)
            (when
              (>= writer 0)
              (when
                (< offset spawn.stdin-len)
                (let
                  [step : i64
                    (syscall
                      1
                      writer
                      (+ spawn.stdin-data offset)
                      (- spawn.stdin-len offset))]
                  (cond
                    [(> step 0)
                      (set! offset (+ offset step))
                      (set! delay 0)]
                    [(or (= step -11) (= step -4)) unit]
                    [(= step -32) (set! offset spawn.stdin-len)]
                    [else
                      (set!
                        failure
                        (if (= step 0)
                          -71
                          step))
                      (break)])))
              (when
                (= offset spawn.stdin-len)
                (linux-contained-close-writer (&mut writer)))))
          (let
            [status : i64
              (if killed?
                (linux-contained-reap-all leader control (&mut writer))
                (linux-contained-drain
                  leader
                  control
                  owner-pidfd
                  (&mut writer)
                  wait-first?))]
            (if (< status 0)
              status
              (if (< failure 0)
                failure
                status))))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-launch
      [spawn : ProcessLinuxSpawn]
      [control : i64]
      [peer : i64]
      [owner-pidfd : i64]
      [inherited-mask : i64]
      [saved-action : i64]
      [section : i64]) : i64
      (unsafe
        (let
          [_result : i64 (syscall 3 peer)]
          unit)
        (let
          [isolated : i64
            (linux-contained-close-foreign
              (& spawn)
              control
              owner-pidfd
              section)]
          (when (< isolated 0) (return isolated)))
        (let
          [action : (Array i64 4) (make-array i64 4)]
          ;; SIG_DFL for SIGCHLD in this supervisor only. The inherited
          ;; blocked mask keeps caller handlers out of the supervisor.
          [reset : i64
            (syscall
              13
              17
              (cast (ptr->int (__tl_array-data action)) : i64)
              saved-action
              8)]
          (when (< reset 0) (return reset)))
        (let
          [subreaper : i64 (syscall 157 36 1 0 0 0)]
          (when (< subreaper 0) (return subreaper)))
        (let
          [session : i64 (syscall 112)]
          (when (< session 0) (return session)))
        (when
          (>= spawn.stdin-w 0)
          (let
            [nonblocking : i64 (syscall 72 spawn.stdin-w 4 2048)]
            (when (< nonblocking 0) (return nonblocking))))
        (let
          [injected : i64 (linux-vfork-injected-result)]
          [leader : i64
            (if (= injected process-linux-no-injection)
              (syscall 58)
              injected)]
          (when (< leader 0) (return leader))
          (when
            (= leader 0)
            (let
              [injected-group : i64
                (linux-child-injected-result
                  process-linux-child-syscall-setpgid)]
              [grouped : i64
                (if (= injected-group process-linux-no-injection)
                  (syscall 109 0 0)
                  injected-group)]
              [disposition : i64 (syscall 13 17 saved-action 0 8)]
              [restored : i64
                (if (< disposition 0)
                  disposition
                  (syscall 14 2 inherited-mask 0 8))]
              (when
                (or (< grouped 0) (< restored 0))
                (linux-child-fail spawn.exec-w spawn.marker-addr 11)))
            (linux-exec-child spawn section false))
          (when
            (>= section 0)
            (let
              [_closed : i64 (syscall 3 section)]
              unit))
          (let
            [_result : i64 (syscall 3 spawn.exec-w)]
            unit)
          (let
            [_result : i64 (syscall 3 spawn.exec-r)]
            unit)
          (let
            [_result : i64 (syscall 3 spawn.stdout-fd)]
            unit)
          (let
            [_result : i64 (syscall 3 spawn.stderr-fd)]
            unit)
          (when
            (>= spawn.stdin-r 0)
            (let
              [_result : i64 (syscall 3 spawn.stdin-r)]
              unit))
          (for [fd (iterator.range 0 3)]
            (unless
              (or
                (= fd spawn.exec-w)
                (= fd spawn.exec-r)
                (= fd spawn.stdout-fd)
                (= fd spawn.stderr-fd)
                (= fd spawn.stdin-r)
                (= fd spawn.stdin-w))
              (let
                [_result : i64 (syscall 3 fd)]
                unit)))
          (linux-contained-send control leader)
          leader)))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-supervisor
      [spawn : ProcessLinuxSpawn]
      [control : i64]
      [peer : i64]
      [owner-pidfd : i64]
      [inherited-mask : i64]
      [section : i64]) : never
      (unsafe
        (let
          [inherited-action : (Array i64 4) (make-array i64 4)]
          [saved-action : i64
            (cast (ptr->int (__tl_array-data inherited-action)) : i64)]
          [leader : i64
            (linux-contained-launch
              spawn
              control
              peer
              owner-pidfd
              inherited-mask
              saved-action
              section)]
          (if (< leader 0)
            (linux-contained-send control leader)
            (linux-contained-send
              control
              (linux-contained-supervise (& spawn) leader control owner-pidfd))))
        (while true
          (let
            [_result : i64 (syscall 60 0)]
            unit))
        (linux-contained-supervisor
          spawn
          control
          peer
          owner-pidfd
          inherited-mask
          section)))))

;: SHUT_WR wakes the supervisor even if an unrelated fork still holds a
;: copy of our socket end. The control endpoint belongs to this child only.
(cfg
  (not windows)
  (unsafe
    (define (linux-contained-shutdown [control : i64]) : i64
      (unsafe
        (let
          [result : i64 -4]
          (while (= result -4)
            (set! result (syscall 48 control 1)))
          result)))))

(cfg
  (not windows)
  (unsafe
    (define (linux-contained-final-message [control : i64]) : i64
      (unsafe
        (let
          [word : i64 (linux-contained-receive control true)]
          (while (or
            (= word process-linux-draining)
            (> word process-linux-rejected-terminal))
            (set! word (linux-contained-receive control true)))
          word)))))

;: Abandon a launch or a consuming owner. Even a failed forced request must
;: release the control peer and reap the supervisor.
(cfg
  (not windows)
  (unsafe
    (define (linux-contained-owner-wait
      [pid : i64]
      [control : i64]
      [force? : bool]) : i64
      (unsafe
        (let
          ;; A consuming natural wait can see a rejected signal too. Shut
          ;; down its endpoint before waiting so the supervisor can proceed.
          [first : i64
            (if force?
              process-linux-draining
              (linux-contained-receive control false))]
          [requested : i64
            (if (or force? (> first process-linux-rejected-terminal))
              (linux-contained-shutdown control)
              0)]
          [waited : i64 (linux-contained-wait4 pid 0 process-linux-wait-clone)]
          (cond
            [(> first process-linux-rejected-live)
              (- process-linux-rejected-live first)]
            [(> first process-linux-rejected-terminal)
              (- process-linux-rejected-terminal first)]
            [(!= first process-linux-draining) first]
            [(< requested 0) requested]
            [(= waited pid) (linux-contained-final-message control)]
            [(< waited 0) waited]
            [else -71]))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-start-contained
      [reservation : (&mut reservation ProcessRuntimeChild)]
      [command : ProcessRuntimeCommand]
      [section : i64]) : ResultProcessRuntimeChild
      (unsafe
        (let
          [spawn : ProcessLinuxSpawn (linux-prepare command 1 false)]
          [sockets : (Array i32 2) (make-array i32 2)]
          [address : i64 (cast (ptr->int (__tl_array-data sockets)) : i64)]
          [opened : i64
            (if spawn.failed
              spawn.failure-result
              (syscall 53 1 0x80005 0 address))]
          (when
            (< opened 0)
            (return
              (linux-failure-child
                (linux-cleanup-spawn
                  spawn
                  (linux-failure-add
                    (linux-failure-none)
                    process-linux-operation-spawn
                    opened)))))
          (let
            [control : i64 (cast (array-ref sockets 0) : i64)]
            [peer : i64 (cast (array-ref sockets 1) : i64)]
            [owner-pidfd : i64 (syscall 434 (syscall 39) 0)]
            [mask : i64 -1]
            [previous : i64 0]
            [old-mask : i64 (cast (ptr->int (ptr-addr-of previous)) : i64)]
            [blocked : i64
              (if (< owner-pidfd 0)
                owner-pidfd
                (syscall
                  14
                  2
                  (cast (ptr->int (ptr-addr-of mask)) : i64)
                  old-mask
                  8))]
            [pid : i64
              (if (< blocked 0)
                blocked
                (syscall 56 0 0 0 0 0))]
            (when
              (= pid 0)
              (linux-contained-supervisor
                spawn
                peer
                control
                owner-pidfd
                old-mask
                section))
            (when
              (= blocked 0)
              (let
                [_result : i64 (syscall 14 2 old-mask 0 8)]
                unit))
            (let
              [failure : ProcessLinuxFailure
                (linux-record-close
                  (linux-record-close
                    (linux-failure-none)
                    (linux-close-if peer))
                  (linux-close-if owner-pidfd))]
              (when
                (< pid 0)
                (set!
                  failure
                  (linux-failure-add-primary
                    failure
                    process-linux-operation-spawn
                    pid))
                (set!
                  failure
                  (linux-record-close failure (linux-close-if control)))
                (return
                  (linux-failure-child (linux-cleanup-spawn spawn failure))))
              (set!
                failure
                (linux-record-close failure (linux-close-if spawn.exec-w)))
              (set!
                failure
                (linux-record-close failure (linux-close-if spawn.stdin-r)))
              (set!
                failure
                (linux-record-close failure (linux-close-if spawn.stdin-w)))
              (let
                [outcome : ProcessLinuxExecOutcome
                  (linux-read-exec-status spawn.exec-r)]
                [launched : i64 (linux-contained-receive control false)]
                (set! failure (linux-record-exec-outcome outcome failure))
                (when
                  (<= launched 0)
                  (set!
                    failure
                    (linux-failure-add-primary
                      failure
                      process-linux-operation-spawn
                      (if (= launched 0)
                        -71
                        launched))))
                (if (not (linux-failure-present? (& failure)))
                  (child-ok
                    (&mut reservation)
                    pid
                    spawn.stdout-fd
                    spawn.stderr-fd
                    0
                    (+ control 1)
                    section)
                  (begin
                    (let
                      [finished : i64
                        (linux-contained-owner-wait pid control true)]
                      (when
                        (and (> launched 0) (< finished 0))
                        (set!
                          failure
                          (linux-failure-add-cleanup
                            failure
                            process-linux-operation-wait
                            finished))))
                    (set!
                      failure
                      (linux-record-close failure (linux-close-if control)))
                    (set!
                      failure
                      (linux-record-close
                        failure
                        (linux-close-if spawn.stdout-fd)))
                    (set!
                      failure
                      (linux-record-close
                        failure
                        (linux-close-if spawn.stderr-fd)))
                    (linux-failure-child failure)))))))))))

;: Reserve capacity before preparing descriptors or executing any child. Every
;: unsuccessful start drops the reservation; success moves its authority out.
(unsafe
  (define (linux-start
    ;; lint-allow: unused-variable -- Linux-only runtime parameter
    [command : ProcessRuntimeCommand]
    ;; lint-allow: unused-variable -- Linux-only contained launch
    [contained? : bool]) : ResultProcessRuntimeChild
    (cfg
      windows
      (stdlib.process_runtime.spawn-error-child)
      (unsafe
        (match (process-runtime-child-reserve)
          [(ProcessRuntimeChildRegistryExhausted)
            (child-spawn-failed "process: child capability registry exhausted")]
          [(ProcessRuntimeChildReserved child)
            (with
              ([reservation child cleanup-process-runtime-child])
              (if contained?
                (cfg
                  (not windows)
                  (linux-start-contained (&mut reservation) command -1)
                  (spawn-error-child))
                (linux-start-reserved (&mut reservation) command)))])))))

;: Close both Linux capture files while preserving any earlier failure.
(cfg
  (not windows)
  (unsafe
    (define (linux-close-captures
      [stdout-fd : i64]
      [stderr-fd : i64]
      [failure : ProcessLinuxFailure]) : ProcessLinuxFailure
      (unsafe
        (linux-record-close
          (linux-record-close failure (linux-close-if stdout-fd))
          (linux-close-if stderr-fd))))))

;: Read live capture only after the selected lifecycle has finalized it.
(cfg
  (not windows)
  (unsafe
    (define (linux-read-and-close
      [stdout-fd : i64]
      [stderr-fd : i64]
      [status : i64]
      [capture? : bool]
      [failure : ProcessLinuxFailure]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [stdout-text : String ""]
          [stderr-text : String ""]
          (when
            capture?
            (match (linux-read-capture stdout-fd)
              [(ProcessLinuxCaptureOk bytes)
                (set! stdout-text (byte_buf.to-string bytes))]
              [(ProcessLinuxCaptureFailed raw-result)
                (set!
                  failure
                  (linux-failure-add-primary
                    failure
                    process-linux-operation-stdout
                    raw-result))])
            (match (linux-read-capture stderr-fd)
              [(ProcessLinuxCaptureOk bytes)
                (set! stderr-text (byte_buf.to-string bytes))]
              [(ProcessLinuxCaptureFailed raw-result)
                (set!
                  failure
                  (linux-failure-add-primary
                    failure
                    process-linux-operation-stderr
                    raw-result))]))
          (set! failure (linux-close-captures stdout-fd stderr-fd failure))
          (if (linux-failure-present? (& failure))
            (linux-failure-output failure)
            (output-ok status stdout-text stderr-text)))))))

;: Linux wait4 reports a stop with low bits 0x7f and continuation as 0xffff.
;: A terminal word encodes either an exit byte or a signal and core-dump bit.
(define (linux-terminal-status? [status : i32]) : bool
  (let
    [value : i64 (cast status : i64)]
    [signal : i64 (bit-and value 0x7f)]
    (and
      (>= value 0)
      (<= value 0xffff)
      (or
        (= (bit-and value 0xff) 0)
        (and (<= value 0xff) (>= signal 1) (<= signal 64))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-finish-child
      [claim : (& ProcessRuntimeChildClaim)]
      [waited : i64]
      [status : i32]) : ResultProcessRuntimeOutput
      (unsafe
        (linux-read-and-close
          claim.stdout-handle
          claim.stderr-handle
          (decode-status status)
          (>= waited 0)
          (if (< waited 0)
            (linux-failure-add
              (linux-failure-none)
              process-linux-operation-wait
              waited)
            (linux-failure-none)))))))

;: Linux wait result and the status word, if the kernel supplied one.
(defstruct ProcessLinuxChildWait
  (:must-use)
  (result i64)
  (status i32))

;: A failed wait leaves the status sentinel intact. The post-reap fault hook
;: also reports failure but preserves the kernel's terminal status.
(cfg
  (not windows)
  (unsafe
    (define (linux-reap-child [pid : i64] [options : i64]) : ProcessLinuxChildWait
      (unsafe
        (let
          [status : i32 -1]
          [result : i64
            (linux-wait-retry
              pid
              (cast (ptr->int (ptr-addr-of status)) : i64)
              options)]
          (ProcessLinuxChildWait result status))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-reap-leased-child
      [claim : (& ProcessRuntimeChildClaim)]
      [authority : (&mut (Box i64))]
      [options : i64]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [waited : ProcessLinuxChildWait (linux-reap-child claim.pid options)]
          (when
            (and
              (!= waited.result -10)
              (not (linux-terminal-status? waited.status)))
            (process-runtime-child-release claim authority false)
            (return (output-wait-failed "process: wait failed")))
          (let
            [result : ResultProcessRuntimeOutput
              (linux-finish-child claim waited.result waited.status)]
            (process-runtime-child-release claim authority true)
            result))))))

;: Wait normally until drain begins. The marker stays queued across retries.
;: Only wait4 on the exact supervisor transfers ownership of its exit event.
(cfg
  (not windows)
  (unsafe
    (define (linux-contained-reap [pid : i64] [control : i64]) : ProcessLinuxChildWait
      (unsafe
        (let
          [status : i32 -1]
          [address : i64 (cast (ptr->int (ptr-addr-of status)) : i64)]
          [flags : i64 (bit-or process-linux-wait-clone 1)]
          [started : i64 -1]
          (while true
            (let
              [result : i64 (linux-raw-wait pid address flags)]
              (unless
                (or (= result 0) (= result -4))
                (return (ProcessLinuxChildWait result status))))
            (if (< started 0)
              (let
                [event : i64 (bit-or control 0x100000000)]
                [polled : i64
                  (syscall 7 (cast (ptr->int (ptr-addr-of event)) : i64) 1 -1)]
                (when (= polled -4) (continue))
                (when (< polled 0) (return (ProcessLinuxChildWait polled -1)))
                (let
                  [word : i64 (linux-contained-read-word control 0x62)]
                  (when
                    (> word process-linux-rejected-terminal)
                    (let
                      [_word : i64 (linux-contained-receive control true)]
                      unit)
                    (return
                      (if (> word process-linux-rejected-live)
                        (ProcessLinuxChildWait
                          (- process-linux-rejected-live word)
                          -3)
                        (ProcessLinuxChildWait
                          (- process-linux-rejected-terminal word)
                          -2)))))
                (set! started (linux-contained-now))
                (when (< started 0) (return (ProcessLinuxChildWait started -1))))
              (let
                [now : i64 (linux-contained-now)]
                (when (< now 0) (return (ProcessLinuxChildWait now -1)))
                (when
                  (>= (- now started) 5000)
                  (return (ProcessLinuxChildWait -110 -1)))
                ;; POLLRDHUP ignores the queued start marker and wakes as the
                ;; supervisor closes its peer at exit. Recheck wait4 after EINTR.
                (let
                  [event : i64 (bit-or control 0x200000000000)]
                  [polled : i64
                    (syscall
                      7
                      (cast (ptr->int (ptr-addr-of event)) : i64)
                      1
                      (- 5000 (- now started)))]
                  (when
                    (and (< polled 0) (!= polled -4))
                    (return (ProcessLinuxChildWait polled -1)))))))
          (ProcessLinuxChildWait -71 -1))))))

;: Linux contained errors are wait failures, retaining the first native
;: operation and any independent cleanup error.
(cfg
  (not windows)
  (define (linux-contained-failure
    [failure : ProcessLinuxFailure]
    [finished? : bool]) : ProcessRuntimeContainedSettlement
    (let
      [normalized : ProcessLinuxFailure (linux-failure-normalize failure)]
      (ProcessRuntimeContainedSettlementFailed
        (ProcessRuntimeWaitFailed (linux-failure-message (& normalized)))
        finished?))))

;: Only the supervisor can acknowledge a terminal, drained target tree.
(cfg
  (not windows)
  (unsafe
    (define (linux-finalize-contained
      [claim : (& ProcessRuntimeChildClaim)]
      [status : i64]
      [failure : ProcessLinuxFailure]) : ProcessRuntimeContainedSettlement
      (unsafe
        (when
          (< status 0)
          (set!
            failure
            (linux-failure-add
              failure
              process-linux-operation-containment
              status)))
        (set!
          failure
          (linux-record-close failure (linux-close-if (- claim.containment 1))))
        (set!
          failure
          (linux-record-close failure (linux-close-if claim.harness-section)))
        (if (linux-failure-present? (& failure))
          (linux-contained-failure
            (linux-close-captures
              claim.stdout-handle
              claim.stderr-handle
              failure)
            true)
          (ProcessRuntimeContainedSettled status))))))

;: Release an unwaitable supervisor and its captures. Shutdown uses the
;: private peer, so it is safe even when the numeric PID no longer identifies it.
(cfg
  (not windows)
  (unsafe
    (define (linux-settle-unwaitable-contained
      [claim : (& ProcessRuntimeChildClaim)]) : ProcessRuntimeContainedSettlement
      (unsafe
        (let
          [control : i64 (- claim.containment 1)]
          [requested : i64 (linux-contained-shutdown control)]
          (linux-finalize-contained
            claim
            (if (< requested 0)
              requested
              (linux-contained-final-message control))
            (linux-failure-add
              (linux-failure-none)
              process-linux-operation-wait
              -10)))))))

(cfg
  (not windows)
  (unsafe
    (define (linux-settle-contained
      [claim : (&mut ProcessRuntimeChildClaim)]
      [force? : bool]) : ProcessRuntimeContainedSettlement
      (unsafe
        (let
          [control : i64 (- claim.containment 1)]
          (when
            (or force? (!= claim.pending-drain 0))
            (let
              [requested : i64 (linux-contained-send control 1)]
              (when
                (and (< requested 0) (!= requested -32) (!= requested -104))
                (return
                  (linux-contained-failure
                    (linux-failure-add
                      (linux-failure-none)
                      process-linux-operation-terminate
                      requested)
                    false)))))
          (set! claim.pending-drain 0)
          (let
            [waited : ProcessLinuxChildWait
              (linux-contained-reap claim.pid control)]
            [terminal? : bool (linux-terminal-status? waited.status)]
            [failure : ProcessLinuxFailure
              (if (and (= waited.result claim.pid) terminal?)
                (linux-failure-none)
                (linux-failure-add
                  (linux-failure-none)
                  (if (= waited.result -110)
                    process-linux-operation-containment
                    process-linux-operation-wait)
                  (if (< waited.result 0)
                    waited.result
                    -71)))]
            (cond
              [(or (= waited.status -2) (= waited.status -3))
                (set!
                  claim.pending-drain
                  (if (= waited.status -2)
                    1
                    0))
                (linux-contained-failure
                  (linux-failure-add
                    (linux-failure-none)
                    process-linux-operation-terminate
                    waited.result)
                  false)]
              [terminal?
                (linux-finalize-contained
                  claim
                  (linux-contained-final-message control)
                  failure)]
              [(= waited.result -10) (linux-settle-unwaitable-contained claim)]
              [else (linux-contained-failure failure false)])))))))

;: The consuming entry is used for drop and releases unused reservations.
(cfg
  (not windows)
  (unsafe
    (define (linux-wait-owned [authority : (Box i64)] [drop? : bool]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [claim : ProcessRuntimeChildClaim
            (process-runtime-child-claim authority)]
          (unless
            claim.ok
            (return
              (output-wait-failed
                "process: invalid or consumed child capability")))
          (when
            (!= claim.containment 0)
            (return
              (match (linux-finalize-contained
                (& claim)
                (linux-contained-owner-wait
                  claim.pid
                  (- claim.containment 1)
                  (or
                    drop?
                    (!= claim.pending-drain 0)
                    (capture-bounded? (& claim))))
                (linux-failure-none))
                [(ProcessRuntimeContainedSettled status)
                  (linux-read-and-close
                    claim.stdout-handle
                    claim.stderr-handle
                    status
                    (and (not drop?) (not (capture-bounded? (& claim))))
                    (linux-failure-none))]
                [(ProcessRuntimeContainedSettlementFailed error _)
                  (output-error error)]
                [(ProcessRuntimeContainedProtectionFailed _ _ error)
                  (output-error error)])))
          (let
            [waited : ProcessLinuxChildWait (linux-reap-child claim.pid 0)]
            (while (and
              (= waited.result claim.pid)
              (not (linux-terminal-status? waited.status)))
              (set! waited (linux-reap-child claim.pid 0)))
            (linux-finish-child (& claim) waited.result waited.status)))))))

;: An ECHILD observation means the PID is no longer waitable by this runtime.
(cfg
  (not windows)
  (unsafe
    (define (linux-release-unwaitable-child
      [claim : (& ProcessRuntimeChildClaim)]
      [authority : (&mut (Box i64))]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [result : ResultProcessRuntimeOutput (linux-finish-child claim -10 0)]
          (process-runtime-child-release claim authority true)
          result)))))

;: Linux x86-64 waitid(P_PID, ..., WEXITED | WNOHANG | WNOWAIT).
;: Leaving the exit event pending preserves the leader until finalization.
;: A matching si_pid is terminal only for CLD_EXITED, CLD_KILLED or CLD_DUMPED.
(cfg
  (not windows)
  (unsafe
    (define (linux-observe-child [pid : i64] [options : i64]) : i64
      (unsafe
        (let
          [info : (Array i32 32) (make-array i32 32)]
          [injected : i64 (linux-injected-result process-linux-syscall-observe)]
          [code : i64
            (linux-injected-result process-linux-syscall-observe-code)]
          [result : i64
            (cond
              [(!= injected process-linux-no-injection) injected]
              [(!= code process-linux-no-injection)
                (set! (array-ref info 2) (cast (neg code) : i32))
                (set! (array-ref info 4) (cast pid : i32))
                0]
              [else
                (syscall
                  247
                  1
                  pid
                  (cast (ptr->int (__tl_array-data info)) : i64)
                  (bit-or 0x1000005 options)
                  0)])]
          [si-pid : i64 (cast (array-ref info 4) : i64)]
          [si-code : i32 (array-ref info 2)]
          (cond
            [(< result 0) result]
            [(= si-pid 0) 0]
            [(!= si-pid pid) -71]
            [(and (>= si-code 1) (<= si-code 3)) 1]
            [else 0]))))))

;: Poll first, then sleep no more than the remaining window or 10 ms.
;: Let the deadline loop recalculate after EINTR instead of restarting a nap.
(cfg
  (not windows)
  (unsafe
    (define (linux-child-window
      [claim : (& ProcessRuntimeChildClaim)]
      [milliseconds : i64]) : ProcessRuntimeChildObservation
      (unsafe
        (let
          [observed : i64
            (linux-observe-child
              claim.pid
              (if (= claim.containment 0)
                0
                process-linux-wait-clone))]
          (cond
            [(= observed 1) (ProcessRuntimeChildExited)]
            [(and (= observed -4) (= milliseconds 0))
              (ProcessRuntimeChildObservationFailed
                "process: child poll interrupted"
                false)]
            [(and (< observed 0) (!= observed -4))
              (ProcessRuntimeChildObservationFailed
                (linux-failure-message
                  (&
                    (linux-failure-add
                      (linux-failure-none)
                      process-linux-operation-wait
                      observed)))
                (= observed -10))]
            [(and
                (!= claim.containment 0)
                (or
                  (!= claim.pending-drain 0)
                  (let
                    [word : i64
                      (linux-contained-read-word (- claim.containment 1) 0x62)]
                    ;; A bounded wait can settle while the supervisor drains.
                    ;; Keep its start marker queued for settlement and retries.
                    (or
                      (> word process-linux-rejected-terminal)
                      (and
                        (capture-bounded? claim)
                        (= word process-linux-draining))))))
              (ProcessRuntimeChildExited)]
            [(= milliseconds 0) (ProcessRuntimeChildRunning)]
            [else
              (let
                [delay : i64
                  (if (< milliseconds 10)
                    milliseconds
                    10)]
                [request : (Array i64 2) (array 0 (* delay 1000000))]
                [slept : i64
                  (syscall
                    35
                    (cast (ptr->int (__tl_array-data request)) : i64)
                    0)]
                (if (or (= slept 0) (= slept -4))
                  (ProcessRuntimeChildRunning)
                  (ProcessRuntimeChildObservationFailed
                    "process: bounded wait backoff failed"
                    false)))]))))))

;: Request SIGKILL only while this lease owns the waitable PID.
(cfg
  (not windows)
  (unsafe
    (define (linux-terminate-child [pid : i64]) : i64
      (unsafe
        (let
          [observed : i64 -4]
          (while (= observed -4)
            (set! observed (linux-observe-child pid 0)))
          (when (!= observed 0) (return observed))
          (let
            [result : i64 -4]
            (while (= result -4)
              (let
                [injected : i64
                  (linux-injected-result process-linux-syscall-kill)]
                (set!
                  result
                  (if (= injected process-linux-no-injection)
                    (syscall 62 pid 9)
                    injected))))
            result))))))

;; ---------------------------------------------------------------------------
;; Windows runtime (kernel32 CreateProcessA with temp-file redirection).
;; ---------------------------------------------------------------------------
;: Whether a Windows argument needs quoting under the Microsoft C argv rules.
(define (windows-arg-needs-quotes? [text : (& text str)]) : bool
  (let
    [n : i64 (string-length text)]
    [i : i64 0]
    [found : bool (= n 0)]
    (while (and (not found) (< i n))
      (let
        [c : char (string-ref text i)]
        (set! found (or (= c ' ') (= c '\t') (= c '"'))))
      (set! i (+ i 1)))
    found))

;: The byte cap includes the final NUL and is conservative for CreateProcessA.
;: Count before allocation; the sentinel 32767 never participates in growth.
(define windows-command-line-max-bytes : i64
  32766)

;: Count one encoded argument, saturating one byte above the command-line cap.
;: argv[0] has pathname quoting rules: backslashes are literal and quotes are
;: rejected by the command validator rather than escaped into another path.
(define (windows-arg-encoded-size [text : (& text str)] [program : bool]) : i64
  (let
    [quoted : bool (windows-arg-needs-quotes? text)]
    [size : i64
      (if quoted
        2
        0)]
    [slashes : i64 0]
    [i : i64 0]
    (while (and
      (< i (string-length text))
      (<= size windows-command-line-max-bytes))
      (let
        [c : char (string-ref text i)]
        (set! size (+ size 1))
        (when
          (and quoted (not program) (= c '"'))
          (set! size (+ size slashes 1)))
        (set!
          slashes
          (if (= c '\\')
            (+ slashes 1)
            0)))
      (set! i (+ i 1)))
    (when (and quoted (not program)) (set! size (+ size slashes)))
    (if (> size windows-command-line-max-bytes)
      32767
      size)))

;: Append a run whose count is bounded by the already validated encoded size.
(define (windows-append-slashes
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [count : i64]) : unit
  (let
    [i : i64 0]
    (while (< i count)
      (byte_buf_core.byte-buf-builder-push out (cast 92 : u8))
      (set! i (+ i 1)))))

;: Encode once into the final writable command buffer. Before a quote a run of
;: n backslashes becomes 2n+1; before the closing quote it becomes 2n. Other
;: runs are literal. Program-name quoting deliberately does not escape slashes.
(define (windows-append-arg
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [text : (& text str)]
  [program : bool]) : unit
  (let
    [quoted : bool (windows-arg-needs-quotes? text)]
    (if (or (not quoted) program)
      (begin
        (when quoted (byte_buf_core.byte-buf-builder-push out (cast 34 : u8)))
        (let
          [i : i64 0]
          (while (< i (string-length text))
            (byte_buf_core.byte-buf-builder-push
              out
              (cast (string-ref text i) : u8))
            (set! i (+ i 1))))
        (when quoted (byte_buf_core.byte-buf-builder-push out (cast 34 : u8))))
      (let
        [i : i64 0]
        [slashes : i64 0]
        (byte_buf_core.byte-buf-builder-push out (cast 34 : u8))
        (while (< i (string-length text))
          (let
            [c : char (string-ref text i)]
            (if (= c '\\')
              (set! slashes (+ slashes 1))
              (begin
                (windows-append-slashes
                  out
                  (if (= c '"')
                    (+ (* slashes 2) 1)
                    slashes))
                (byte_buf_core.byte-buf-builder-push out (cast c : u8))
                (set! slashes 0))))
          (set! i (+ i 1)))
        (windows-append-slashes out (* slashes 2))
        (byte_buf_core.byte-buf-builder-push out (cast 34 : u8))))))

;: Return the encoded size or the saturating over-limit sentinel. Public
;: validation already bounds every field/count and rejects embedded NULs.
(define (windows-cmdline-size [command : (& command ProcessRuntimeCommand)]) : i64
  (let
    [size : i64 (windows-arg-encoded-size (& command.executable) true)]
    [i : i64 0]
    (while (and
      (< i (array-length command.argv.slots))
      (<= size windows-command-line-max-bytes))
      (set!
        size
        (+
          size
          1
          (windows-arg-encoded-size (& (array-ref command.argv.slots i)) false)))
      (set! i (+ i 1)))
    (if (> size windows-command-line-max-bytes)
      32767
      size)))

;: Reject unrepresentable argv[0] and oversized commands before any OS action.
(define (windows-cmdline-error [command : (& command ProcessRuntimeCommand)]) : ProcessRuntimeMaybeString
  (let
    [i : i64 0]
    (while (< i (string-length (& command.executable)))
      (when
        (= (string-ref (& command.executable) i) '"')
        (return (some-string "process: Windows executable path contains quote")))
      (set! i (+ i 1)))
    (if (> (windows-cmdline-size command) windows-command-line-max-bytes)
      (some-string "process: Windows command line exceeds 32767-byte limit")
      (no-string))))

;: Join validated executable/argv without a shell or intermediate argument
;: strings. The final NUL-terminated io.c-string copy is writable for Win32.
(define (windows-cmdline [command : (& command ProcessRuntimeCommand)]) : String
  (let
    [line : byte_buf_core.ByteBufBuilder
      (byte_buf_core.byte-buf-builder-with-capacity
        (windows-cmdline-size command))]
    [index : i64 0]
    (windows-append-arg (&mut line) (& command.executable) true)
    (while (< index (array-length command.argv.slots))
      (byte_buf_core.byte-buf-builder-push (&mut line) (cast 32 : u8))
      (windows-append-arg
        (&mut line)
        (& (array-ref command.argv.slots index))
        false)
      (set! index (+ index 1)))
    (byte_buf_core.byte-buf-builder-to-string (& line))))

;: Append the NUL-terminated C string at `addr` (including its NUL) onto a block.
;: Private Windows environment block builder; `CreateProcessA` consumes only the
;: final raw byte block, and no growable byte array escapes this module.
(cfg
  windows
  (unsafe
    (define (windows-push-cstr
      [block : (&mut block byte_buf_core.ByteBufBuilder)]
      [addr : i64]) : unit
      (unsafe
        (let
          [ptr : (Ptr u8) (stdlib.process_runtime.addr->ptr addr)]
          [i : i64 0]
          [done : bool false]
          (while (not done)
            (let
              [byte : i64 (stdlib.process_runtime.byte-at ptr i)]
              (byte_buf_core.byte-buf-builder-push block (cast byte : u8))
              (if (= byte 0)
                (set! done true)
                (set! i (+ i 1)))))
          unit)))))

;: Build the CreateProcessA environment block holding exactly the `env` rows
;: and return its address, never 0. Rows are emitted in the order
;: CreateProcess requires (`env-windows-order`), each `NAME=VALUE` NUL
;: terminated, then one more NUL; zero rows give the two-NUL empty block. The
;: parent environment is not read.
(cfg
  windows
  (unsafe
    (define (windows-build-exact-env [env : (& env ProcessRuntimeEnvList)]) : i64
      (unsafe
        (let
          [order : (__tl_dyn-array i64)
            (stdlib.process_runtime.env-windows-order env)]
          [count : i64 (array-length order)]
          [block : byte_buf_core.ByteBufBuilder
            (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
          [k : i64 0]
          (while (< k count)
            (let
              [entry : (& env ProcessRuntimeEnvEntry)
                (& (array-ref env.slots (array-ref order k)))]
              [cstr : (__tl_dyn-array u8)
                (stdlib.process_runtime.env-cstring
                  (& entry.name)
                  (& entry.value))]
              (stdlib.process_runtime.windows-push-cstr
                (&mut block)
                (stdlib.process_runtime.array-u8-addr (& cstr))))
            (set! k (+ k 1)))
          (when
            (= count 0)
            (byte_buf_core.byte-buf-builder-push (&mut block) (cast 0 : u8)))
          (byte_buf_core.byte-buf-builder-push (&mut block) (cast 0 : u8))
          (stdlib.process_runtime.byte-builder-addr block))))))

;; The native failure matrix changes only selected results. Cleanup injections
;; perform the real release before reporting the forced error.
(cfg
  (all windows process-windows-test-hooks)
  (unsafe
    (extern (win-set-last-error [code : i32]) : unit (:symbol "SetLastError"))))

(cfg
  (all windows process-windows-test-hooks)
  (define windows-test-operation : i64
    0))
(cfg
  (all windows process-windows-test-hooks)
  (define windows-test-occurrence : i64
    0))
(cfg
  (all windows process-windows-test-hooks)
  (define windows-test-cleanup-operation : i64
    0))

(cfg
  (all windows process-windows-test-hooks)
  (define (windows-test-arm [op : i64] [occurrence : i64] [cleanup : i64]) : unit
    (unsafe
      ;; The stdin worker can consume a fault while another child is being waited.
      (process-runtime-child-registry-lock!)
      (set! windows-test-operation op)
      (set! windows-test-occurrence occurrence)
      (set! windows-test-cleanup-operation cleanup)
      (process-runtime-child-registry-unlock!))))

(cfg
  (all windows process-windows-test-hooks)
  (unsafe
    (define (windows-test-take [op : i64]) : bool
      (unsafe
        (process-runtime-child-registry-lock!)
        (let
          [code : i32 0]
          (when
            (= op windows-test-operation)
            (set! windows-test-occurrence (- windows-test-occurrence 1))
            (when
              (= windows-test-occurrence 0)
              (set! windows-test-operation 0)
              (set! code 1234)))
          (when
            (and (= code 0) (= op windows-test-cleanup-operation))
            (set! windows-test-cleanup-operation 0)
            (set! code 1235))
          (process-runtime-child-registry-unlock!)
          (when (!= code 0) (win-set-last-error code))
          (!= code 0))))))

;: The spawn state owns each nonzero handle until it transfers or closes it.
;: Creation and stdio preparation are independent of waiting and capture.
(cfg
  windows
  (defstruct ProcessWindowsSpawn
    (:must-use)
    (stdin-read i64)
    (stdin-write i64)
    (stdout i64)
    (stderr i64)
    (process i64)
    (thread i64)))

;: Keep the first operation failure and the first independent cleanup failure.
(cfg
  windows
  (defstruct ProcessWindowsFailure
    (:must-use)
    (operation String)
    (code i64)
    (spawn? bool)
    (cleanup String)
    (cleanup-code i64)))

;: Store the first operation failure, even if a cleanup failure came earlier.
(cfg
  windows
  (define (windows-fail
    [failure : (&mut ProcessWindowsFailure)]
    [operation : String]
    [code : i64]
    [spawn? : bool]) : unit
    (when
      (= (__tl_string_length (& failure.operation)) 0)
      (set! failure.operation operation)
      (set! failure.code code)
      (set! failure.spawn? spawn?))))

;: Record the Win32 status before any subsequent native operation.
(cfg
  windows
  (unsafe
    (define (windows-last-error) : i64
      (unsafe
        (windows-exit-dword->status (win-get-last-error))))))

;: Record cleanup independently of the primary operation.
(cfg
  windows
  (define (windows-cleanup-failed
    [failure : (&mut ProcessWindowsFailure)]
    [operation : String]
    [code : i64]) : unit
    (when
      (= (__tl_string_length (& failure.cleanup)) 0)
      (set! failure.cleanup operation)
      (set! failure.cleanup-code code))))

;: Render a standalone cleanup error or keep it after the primary failure.
(cfg
  windows
  (define (windows-failure-error [failure : (& ProcessWindowsFailure)]) : ProcessRuntimeError
    (if (= (__tl_string_length (& failure.operation)) 0)
      (ProcessRuntimeWaitFailed
        (str_cat.str-cat
          "process: "
          (string.copy (& failure.cleanup))
          " failed ("
          (string.int->string failure.cleanup-code)
          ")"))
      (let
        [primary : String
          (str_cat.str-cat
            "process: "
            (string.copy (& failure.operation))
            " failed ("
            (string.int->string failure.code)
            ")")]
        [message : String
          (if (= (__tl_string_length (& failure.cleanup)) 0)
            primary
            (str_cat.str-cat
              primary
              "; cleanup: "
              (string.copy (& failure.cleanup))
              " failed ("
              (string.int->string failure.cleanup-code)
              ")"))]
        (if failure.spawn?
          (ProcessRuntimeSpawnFailed message)
          (ProcessRuntimeWaitFailed message))))))

;: Release an exclusively owned handle once, including after a failed close.
(cfg
  windows
  (unsafe
    (define (windows-close-owned
      [slot : (&mut i64)]
      [failure : (&mut ProcessWindowsFailure)]
      [operation : String]) : unit
      (unsafe
        (let
          [handle : i64 (deref slot)]
          (set! (deref slot) 0)
          (when
            (and
              (!= handle 0)
              (=
                (let
                  [released : i32 (win-close-handle handle)]
                  (if (and
                    (!= released 0)
                    (cfg
                      process-windows-test-hooks
                      (windows-test-take 24)
                      false))
                    0
                    released))
                0))
            (windows-cleanup-failed failure operation (windows-last-error))))))))

;: Windows enforces a 32767-byte ANSI CreateProcess environment block limit.
(cfg
  windows
  (define windows-env-cap : i64
    32767))

;: Copy an inherited snapshot with explicit bounds through both terminators.
;: GetEnvironmentStringsA guarantees an accessible double-NUL-terminated block.
(cfg
  windows
  (unsafe
    (define (windows-copy-inherited-env
      [base : (Ptr u8)]
      [overrides : (& (__tl_dyn-array u64))]
      [block : (&mut byte_buf_core.ByteBufBuilder)]
      [failure : (&mut ProcessWindowsFailure)]) : bool
      (unsafe
        (let
          [i : i64 0]
          (when
            (= (byte-at base 0) 0)
            (if (= (byte-at base 1) 0)
              (return true)
              (begin
                (windows-fail failure "environment snapshot terminator" 13 true)
                (return false))))
          (while (< i windows-env-cap)
            (when (= (byte-at base i) 0) (return true))
            (let
              [start : i64 i]
              [entry : (Ptr u8) (ptr-offset base start)]
              (while (and (< i windows-env-cap) (!= (byte-at base i) 0))
                (set! i (+ i 1)))
              (when (= i windows-env-cap) (break))
              (when
                (not (inherited-overridden? entry overrides true))
                (windows-push-cstr block (cast (ptr->int entry) : i64)))
              (set! i (+ i 1))))
          (windows-fail
            failure
            "environment snapshot length or terminator"
            203
            true)
          false)))))

;; Feed readable, owned malformed snapshots to the validator. The original
;; Win32 allocation remains owned by the caller and is still released.
(cfg
  (all windows process-windows-test-hooks)
  (unsafe
    (define (windows-test-copy-env
      [base : (Ptr u8)]
      [overrides : (& (__tl_dyn-array u64))]
      [block : (&mut byte_buf_core.ByteBufBuilder)]
      [failure : (&mut ProcessWindowsFailure)]) : bool
      (unsafe
        (cond
          [(windows-test-take 26)
            (let
              [invalid : (Array u8 2) (array (cast 0 : u8) (cast 1 : u8))]
              (windows-copy-inherited-env
                (ptr-cast (__tl_array-data invalid) : (Ptr u8))
                overrides
                block
                failure))]
          [(windows-test-take 27)
            (let
              [invalid : (__tl_dyn-array u8)
                (__tl_make-array u8 windows-env-cap)]
              [index : i64 0]
              (while (< index windows-env-cap)
                (set! (array-ref invalid index) (cast 1 : u8))
                (set! index (+ index 1)))
              (windows-copy-inherited-env
                (io.array-const-ptr invalid)
                overrides
                block
                failure))]
          [else (windows-copy-inherited-env base overrides block failure)])))))

;: Build the override block and release the snapshot on every acquired path.
;: A zero address without an error asks CreateProcess to inherit unchanged.
(cfg
  windows
  (unsafe
    (define (windows-build-policy-env
      [policy : i64]
      [env : (& env ProcessRuntimeEnvList)]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (when
          (= policy process-runtime-env-exact)
          (return (windows-build-exact-env env)))
        (let
          [count : i64 (array-length env.slots)]
          (when (= count 0) (return 0))
          (let
            [overrides : (__tl_dyn-array u64) (build-override-cstrings env)]
            [block : byte_buf_core.ByteBufBuilder
              (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
            [base : (Ptr u8)
              (if (cfg process-windows-test-hooks (windows-test-take 10) false)
                (addr->ptr 0)
                (win-get-environment-strings))]
            (when
              (= (ptr->int base) 0)
              (windows-fail
                failure
                "GetEnvironmentStringsA"
                (windows-last-error)
                true)
              (return 0))
            (let
              [copied? : bool
                (cfg
                  process-windows-test-hooks
                  (windows-test-copy-env
                    base
                    (& overrides)
                    (&mut block)
                    failure)
                  (windows-copy-inherited-env
                    base
                    (& overrides)
                    (&mut block)
                    failure))]
              (when
                (=
                  (let
                    [released : i32 (win-free-environment-strings base)]
                    (if (and
                      (!= released 0)
                      (cfg
                        process-windows-test-hooks
                        (windows-test-take 11)
                        false))
                      0
                      released))
                  0)
                (let
                  [code : i64 (windows-last-error)]
                  (if copied?
                    (windows-fail failure "FreeEnvironmentStringsA" code true)
                    (windows-cleanup-failed
                      failure
                      "FreeEnvironmentStringsA"
                      code)))
                (return 0))
              (when (not copied?) (return 0)))
            (let
              [i : i64 0]
              (while (< i count)
                (unless
                  (array-ref env.slots i).unset?
                  (let
                    [entry : (& env ProcessRuntimeEnvEntry)
                      (& (array-ref env.slots i))]
                    [entry-size : i64
                      (+
                        2
                        (+
                          (__tl_string_length (& entry.name))
                          (__tl_string_length (& entry.value))))]
                    (when
                      (>=
                        (+
                          (byte_buf_core.byte-buf-builder-len (& block))
                          entry-size)
                        windows-env-cap)
                      (windows-fail failure "environment block length" 203 true)
                      (return 0))
                    (windows-push-cstr
                      (&mut block)
                      (cast (array-ref overrides i) : i64))))
                (set! i (+ i 1))))
            (when
              (= (byte_buf_core.byte-buf-builder-len (& block)) 0)
              (byte_buf_core.byte-buf-builder-push (&mut block) (cast 0 : u8)))
            (byte_buf_core.byte-buf-builder-push (&mut block) (cast 0 : u8))
            (byte-builder-addr block)))))))

;: Duplicate a caller handle for the child or open NUL for a missing stream.
;: The source handle is borrowed and its inheritance flags are never changed.
(cfg
  windows
  (unsafe
    (define (windows-duplicate-standard-handle
      [which : i32]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (let
          [source : i64
            (if (cfg process-windows-test-hooks (windows-test-take 1) false)
              -1
              (win-get-std-handle which))]
          (when
            (= source -1)
            (windows-fail failure "GetStdHandle" (windows-last-error) true)
            (return 0))
          (when
            (= source 0)
            (let
              [name : (__tl_dyn-array u8) (io.c-string "NUL")]
              [security : (Array u64 3) (windows-inheritable-security)]
              [access : i64
                (if (= which -10)
                  0x80000000
                  0x40000000)]
              [handle : i64
                (win-create-file
                  (io.array-const-ptr name)
                  access
                  3
                  (cast (ptr->int (__tl_array-data security)) : i64)
                  3
                  0x80
                  0)]
              (when
                (= handle -1)
                (windows-fail
                  failure
                  "CreateFileA(NUL)"
                  (windows-last-error)
                  true)
                (return 0))
              (return handle)))
          (let
            [current : i64 (win-get-current-process)]
            [copy : (Array i64 1) (make-array i64 1)]
            (when
              (=
                (if (cfg process-windows-test-hooks (windows-test-take 2) false)
                  0
                  (win-duplicate-handle
                    current
                    source
                    current
                    (__tl_array-data copy)
                    0
                    1
                    2))
                0)
              (windows-fail failure "DuplicateHandle" (windows-last-error) true)
              (return 0))
            (array-ref copy 0)))))))

;: SECURITY_ATTRIBUTES on Windows x64 with bInheritHandle set.
(cfg
  windows
  (define (windows-inheritable-security) : (Array u64 3)
    (array (cast 24 : u64) (cast 0 : u64) (cast 1 : u64))))

(cfg
  windows
  (define windows-capture-sequence : i64
    0))

;: CREATE_NEW binds deletion to the very first handle to each capture.
(cfg
  windows
  (unsafe
    (define (windows-make-temp-file
      [private-reader? : bool]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (let
          [path : (Array u8 320) (make-array u8 320)]
          [path-len : i32
            (if (cfg process-windows-test-hooks (windows-test-take 5) false)
              0
              (if (cfg process-windows-test-hooks (windows-test-take 6) false)
                320
                (win-get-temp-path 320 (__tl_array-data path))))]
          (when
            (= path-len 0)
            (windows-fail failure "GetTempPathA" (windows-last-error) true)
            (return 0))
          (when
            (>= (cast path-len : u32) 320)
            (windows-fail
              failure
              "GetTempPathA required length"
              (cast (cast path-len : u32) : i64)
              true)
            (return 0))
          (let
            [prefix : String
              (str_cat.str-cat
                (io.copy-c-string (ptr-cast (__tl_array-data path) : (Ptr u8)))
                "tlp"
                (string.int->string (fs.process-id))
                "-")]
            [security : (Array u64 3) (windows-inheritable-security)]
            (for [_attempt (iterator.range 0 128)]
              (let
                [sequence : i64
                  (atomic-fetch-add! (ptr-addr-of windows-capture-sequence) 1)]
                [name : String
                  (str_cat.str-cat
                    (string.copy (& prefix))
                    (string.int->string sequence)
                    ".tmp")]
                [path-bytes : (__tl_dyn-array u8) (io.c-string (& name))]
                [handle : i64
                  (if (cfg
                    process-windows-test-hooks
                    (windows-test-take 8)
                    false)
                    -1
                    (win-create-file
                      (io.array-const-ptr path-bytes)
                      (if private-reader?
                        0x80000000
                        0xc0000000)
                      (if private-reader?
                        7
                        0)
                      (if private-reader?
                        0
                        (cast (ptr->int (__tl_array-data security)) : i64))
                      1
                      0x4000100
                      0))]
                (when
                  (!= handle -1)
                  (cfg
                    process-windows-test-hooks
                    (when
                      (windows-test-take 49)
                      (io.write-print-piece 1 false (& name))
                      (io.platform-exit
                        (if (=
                          (io.io-win-get-file-attributes
                            (io.array-const-ptr path-bytes))
                          -1)
                          75
                          74))))
                  (return handle))
                (let
                  [code : i64 (windows-last-error)]
                  (unless
                    (= code 80)
                    (windows-fail failure "CreateFileA(capture)" code true)
                    (return 0)))))
            (windows-fail failure "CreateFileA(capture)" 80 true)
            0))))))

;; A nonblocking WriteFile may report zero if the entire request exceeds
;; the pipe quota, even with an empty pipe. Size each request to fit.
(cfg
  windows
  (define windows-stdin-buffer-size : i32
    65536))

(cfg
  windows
  (unsafe
    (extern (win-get-process-heap) : i64 (:symbol "GetProcessHeap"))))

(cfg
  windows
  (unsafe
    (extern (win-heap-alloc [heap : i64] [flags : i32] [size : i64]) : (MutPtr
      ProcessWindowsStdin) (:symbol "HeapAlloc"))))

(cfg
  windows
  (unsafe
    (extern (win-heap-free
      [heap : i64]
      [flags : i32]
      [block : (MutPtr ProcessWindowsStdin)]) : i32 (:symbol "HeapFree"))))

(cfg
  windows
  (unsafe
    (extern (win-sleep [milliseconds : i32]) : unit (:symbol "Sleep"))))

;: Heap-owned state followed by a copy of the exact stdin bytes. The worker
;: uses no caller arena data. The trampoline stores completion in the first
;: word. Only the worker closes the writer after launch.
(cfg
  windows
  (defstruct ProcessWindowsStdin
    (:opaque)
    (completed i64)
    (thread i64)
    (writer i64)
    (process i64)
    (size i64)
    (failure ProcessWindowsFailure)))

;: Prepare only the child's three standard streams. The synchronous pipe writer
;: stays private and is used after the child has started reading.
(cfg
  windows
  (unsafe
    (define (windows-prepare-stdio
      [state : (&mut ProcessWindowsSpawn)]
      [failure : (&mut ProcessWindowsFailure)]
      [configured-stdin? : bool]
      [capture? : bool]
      [stdout-to-stderr : bool]
      [private-reader? : bool]) : bool
      (unsafe
        (if configured-stdin?
          (let
            [ends : (Array i64 2) (make-array i64 2)]
            [pipe : (MutPtr i64) (__tl_array-data ends)]
            [nowait : (Array i32 1) (array (cast 1 : i32))]
            (when
              (=
                (if (cfg process-windows-test-hooks (windows-test-take 3) false)
                  0
                  (win-create-pipe
                    pipe
                    (ptr-offset pipe 1)
                    0
                    windows-stdin-buffer-size))
                0)
              (windows-fail failure "CreatePipe" (windows-last-error) true)
              (return false))
            (set! state.stdin-read (array-ref ends 0))
            (set! state.stdin-write (array-ref ends 1))
            ;; PIPE_NOWAIT applies only to the private writer. The inherited
            ;; reader retains its ordinary blocking ReadFile semantics.
            (when
              (=
                (if (cfg
                  process-windows-test-hooks
                  (windows-test-take 28)
                  false)
                  0
                  (win-set-named-pipe-handle-state
                    state.stdin-write
                    (__tl_array-data nowait)
                    0
                    0))
                0)
              (windows-fail
                failure
                "SetNamedPipeHandleState(stdin)"
                (windows-last-error)
                true)
              (return false))
            (when
              (=
                (if (cfg process-windows-test-hooks (windows-test-take 4) false)
                  0
                  (win-set-handle-information state.stdin-read 1 1))
                0)
              (windows-fail
                failure
                "SetHandleInformation(stdin reader)"
                (windows-last-error)
                true)
              (return false)))
          (set!
            state.stdin-read
            (windows-duplicate-standard-handle -10 failure)))
        (when (= state.stdin-read 0) (return false))
        (set!
          state.stdout
          (if capture?
            (windows-make-temp-file private-reader? failure)
            (windows-duplicate-standard-handle
              (if stdout-to-stderr
                -12
                -11)
              failure)))
        (when (= state.stdout 0) (return false))
        (set!
          state.stderr
          (if capture?
            (windows-make-temp-file private-reader? failure)
            (windows-duplicate-standard-handle -12 failure)))
        (!= state.stderr 0)))))

;: Create a child using STARTUPINFOEXA and a three-handle allowlist. On success
;: the caller owns the process and its initial thread through the spawn state.
(cfg
  windows
  (unsafe
    (define (windows-create
      [command : (& ProcessRuntimeCommand)]
      [job : i64]
      [stdout : i64]
      [stderr : i64]
      [state : (&mut ProcessWindowsSpawn)]
      [failure : (&mut ProcessWindowsFailure)]) : bool
      (unsafe
        (let
          [env : i64
            (windows-build-policy-env
              (command-env-policy command)
              (command-env command)
              failure)]
          (when
            (or
              (not (= (__tl_string_length (& failure.operation)) 0))
              (not (= (__tl_string_length (& failure.cleanup)) 0)))
            (return false))
          (let
            [appname : (__tl_dyn-array u8)
              (io.c-string (command-executable command))]
            [cmdline : (__tl_dyn-array u8)
              (io.c-string (windows-cmdline command))]
            [cwd : i64 (maybe-cstring-addr (command-cwd command))]
            [startup : (Array u64 14) (make-array u64 14)]
            [procinfo : (Array u64 3) (make-array u64 3)]
            [handles : (Array u64 3) (make-array u64 3)]
            [size : (Array u64 1) (make-array u64 1)]
            [size-ptr : (MutPtr u64) (__tl_array-data size)]
            [count : i32
              (if (= job 0)
                1
                2)]
            [jobs : (Array i64 1) (array job)]
            [sized : i32
              (if (cfg process-windows-test-hooks (windows-test-take 12) false)
                0
                (win-init-attribute-list 0 count 0 size-ptr))]
            [size-code : i64 (windows-last-error)]
            (when
              (or
                (!= sized 0)
                (!= size-code 122)
                (= (array-ref size 0) 0)
                (> (array-ref size 0) 0x7ffffffffffffff8))
              (windows-fail
                failure
                "InitializeProcThreadAttributeList(size)"
                size-code
                true)
              (return false))
            (let
              [attributes : (__tl_dyn-array u64)
                (__tl_make-array
                  u64
                  (cast (/ (+ (array-ref size 0) 7) 8) : i64))]
              [list : i64 (array-u64-addr (& attributes))]
              (when
                (=
                  (if (cfg
                    process-windows-test-hooks
                    (windows-test-take 13)
                    false)
                    0
                    (win-init-attribute-list list count 0 size-ptr))
                  0)
                (windows-fail
                  failure
                  "InitializeProcThreadAttributeList"
                  (windows-last-error)
                  true)
                (return false))
              ;; STARTUPINFOEXA extends the 104-byte STARTUPINFOA with the attribute-list pointer.
              (set! (array-ref startup 0) (cast 112 : u64))
              (set! (array-ref startup 7) (shl (cast 0x100 : u64) 32))
              (set! (array-ref startup 10) (cast state.stdin-read : u64))
              (set! (array-ref startup 11) (cast stdout : u64))
              (set! (array-ref startup 12) (cast stderr : u64))
              (set! (array-ref startup 13) (cast list : u64))
              (set! (array-ref handles 0) (cast state.stdin-read : u64))
              (set! (array-ref handles 1) (cast stdout : u64))
              (set! (array-ref handles 2) (cast stderr : u64))
              (cond
                [(=
                    (if (cfg
                      process-windows-test-hooks
                      (windows-test-take 14)
                      false)
                      0
                      (win-update-attribute
                        list
                        0
                        0x20002
                        (cast (ptr->int (__tl_array-data handles)) : i64)
                        24
                        0
                        0))
                    0)
                  (windows-fail
                    failure
                    "UpdateProcThreadAttribute"
                    (windows-last-error)
                    true)]
                [(and
                    (!= job 0)
                    (=
                      (if (cfg
                        process-windows-test-hooks
                        (windows-test-take 42)
                        false)
                        0
                        (win-update-attribute
                          list
                          0
                          0x2000d
                          (cast (ptr->int (__tl_array-data jobs)) : i64)
                          8
                          0
                          0))
                      0))
                  (windows-fail
                    failure
                    "UpdateProcThreadAttribute(job list)"
                    (windows-last-error)
                    true)]
                [(=
                    (if (cfg
                      process-windows-test-hooks
                      (windows-test-take 15)
                      false)
                      0
                      (win-create-process
                        (array-u8-addr (& appname))
                        (array-u8-addr (& cmdline))
                        0
                        0
                        1
                        (if (!= job 0)
                          0x80004
                          0x80000)
                        env
                        cwd
                        (cast (ptr->int (__tl_array-data startup)) : i64)
                        (cast (ptr->int (__tl_array-data procinfo)) : i64)))
                    0)
                  (windows-fail
                    failure
                    "CreateProcessA"
                    (windows-last-error)
                    true)]
                [else
                  ;; Publish the PID and exit before resuming or registering the child.
                  (cfg
                    process-windows-test-hooks
                    (when
                      (and (!= job 0) (windows-test-take 46))
                      (io.write-print-piece
                        1
                        false
                        (string.int->string
                          (cast (cast (array-ref procinfo 2) : u32) : i64)))
                      (io.platform-exit 73)))
                  (set! state.process (cast (array-ref procinfo 0) : i64))
                  (set! state.thread (cast (array-ref procinfo 1) : i64))])
              (win-delete-attribute-list list)
              (!= state.process 0))))))))

;: Read an entire seekable capture or record the failed seek or read.
(cfg
  windows
  (unsafe
    (define (windows-read-handle-to-string
      [handle : i64]
      [failure : (&mut ProcessWindowsFailure)]
      [read-operation : String]) : String
      (unsafe
        (let
          [end : i64 (capture-seek handle 2)]
          (when
            (< end 0)
            (windows-fail failure "SetFilePointerEx(end)" (neg end) false)
            (return ""))
          (when (= end 0) (return ""))
          (let
            [position : i64 (capture-seek handle 0)]
            (when
              (< position 0)
              (windows-fail
                failure
                "SetFilePointerEx(begin)"
                (neg position)
                false)
              (return ""))
            (when
              (!= position 0)
              (windows-fail
                failure
                "SetFilePointerEx(begin position)"
                position
                false)
              (return "")))
          (let
            [buf : (__tl_dyn-array u8) (__tl_make-array u8 end)]
            (match (capture-read-exact handle (&mut buf) false)
              [(CaptureReadComplete)
                (string-from-bytes (io.array-const-ptr buf) end)]
              [(CaptureReadIncomplete error)
                (match error
                  [(CaptureReadFailed code)
                    (windows-fail failure read-operation (neg code) false)]
                  [(or (CaptureShortRead _ step)
                       (CaptureInvalidReadCount _ step))
                    (windows-fail
                      failure
                      "ReadFile(capture progress)"
                      step
                      false)]
                  [_ (io.panic "unexpected capture read error")])
                ""])))))))

;: Feed exact bytes. A child that closes stdin can still finish normally.
(cfg
  windows
  (unsafe
    (define (windows-write-stdin
      [handle : i64]
      [process : i64]
      [data : (Ptr u8)]
      [size : i64]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (let
          [written : (Array i32 1) (make-array i32 1)]
          [offset : i64 0]
          (while (< offset size)
            (let
              [remaining : i64 (- size offset)]
              [chunk : i64
                (if (> remaining (cast windows-stdin-buffer-size : i64))
                  (cast windows-stdin-buffer-size : i64)
                  remaining)]
              (when
                (=
                  (if (cfg
                    process-windows-test-hooks
                    (windows-test-take 16)
                    false)
                    0
                    (io.io-win-write-file
                      handle
                      (ptr-offset data offset)
                      (cast
                        (cfg
                          process-windows-test-hooks
                          (if (windows-test-take 25)
                            1
                            chunk)
                          chunk)
                        : i32)
                      (__tl_array-data written)
                      0))
                  0)
                (let
                  [code : i64 (windows-last-error)]
                  ;; ERROR_BROKEN_PIPE or ERROR_NO_DATA.
                  (unless
                    (or (= code 109) (= code 232))
                    (windows-fail failure "WriteFile(stdin)" code false))
                  (return unit)))
              (let
                [step : i64 (cast (array-ref written 0) : i64)]
                (when
                  (or (< step 0) (> step chunk))
                  (windows-fail failure "WriteFile(stdin progress)" step false)
                  (return unit))
                (set! offset (+ offset step))
                ;; A full byte pipe can return success with zero progress.
                ;; Back off on the process handle and abandon any remaining
                ;; bytes when the direct child exits, even with other readers.
                (when
                  (< offset size)
                  (let
                    [wait : i32
                      (if (cfg
                        process-windows-test-hooks
                        (windows-test-take 29)
                        false)
                        -1
                        (win-wait-single
                          process
                          (if (= step 0)
                            1
                            0)))]
                    (unless
                      (= wait 258)
                      (when
                        (!= wait 0)
                        (windows-fail
                          failure
                          "WaitForSingleObject(stdin)"
                          (if (= wait -1)
                            (windows-last-error)
                            (windows-exit-dword->status wait))
                          false))
                      (return unit))))))))))))

;: Request forceful termination. An already signaled process retains its
;: natural exit code. Callers still own the process handle on error.
(cfg
  windows
  (unsafe
    (define (windows-request-termination [handle : i64]) : i64
      (unsafe
        (if (=
          (if (cfg process-windows-test-hooks (windows-test-take 32) false)
            0
            (win-terminate-process handle 1))
          0)
          (let
            [code : i64 (windows-last-error)]
            (if (and (= code 5) (= (win-wait-single handle 0) 0))
              0
              code))
          0)))))

;: Stop and reap a child when the normal wait or post-create setup fails.
(cfg
  windows
  (unsafe
    (define (windows-abort-child
      [handle : i64]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (if (= (win-terminate-process handle 1) 0)
          (let
            [code : i64 (windows-last-error)]
            ;; ERROR_ACCESS_DENIED also means the child already exited.
            (unless
              (and (= code 5) (= (win-wait-single handle 0) 0))
              (windows-cleanup-failed failure "TerminateProcess" code)))
          (let
            [reap : i32 (win-wait-single handle -1)]
            (when
              (!= reap 0)
              (windows-cleanup-failed
                failure
                "WaitForSingleObject(cleanup)"
                (if (= reap -1)
                  (windows-last-error)
                  (windows-exit-dword->status reap))))))))))

;: Read the wait DWORD through the shared native fault adapter.
(cfg
  windows
  (unsafe
    (define (windows-process-wait [handle : i64] [milliseconds : i32]) : i32
      (unsafe
        (if (cfg process-windows-test-hooks (windows-test-take 17) false)
          -1
          (if (cfg process-windows-test-hooks (windows-test-take 18) false)
            258
            (win-wait-single handle milliseconds)))))))

;: Retrieve the unsigned exit status after observing a signaled process.
(cfg
  windows
  (unsafe
    (define (windows-child-exit-code
      [handle : i64]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (let
          [code : (Array i32 1) (make-array i32 1)]
          (when
            (=
              (if (cfg process-windows-test-hooks (windows-test-take 19) false)
                0
                (win-get-exit-code handle (__tl_array-data code)))
              0)
            (windows-fail
              failure
              "GetExitCodeProcess"
              (windows-last-error)
              false)
            (return 0))
          (windows-exit-dword->status (array-ref code 0)))))))

;: The existing synchronous and blocking wait path aborts on a native wait
;: failure before releasing its handles.
(cfg
  windows
  (unsafe
    (define (windows-wait-terminal
      [handle : i64]
      [failure : (&mut ProcessWindowsFailure)]) : bool
      (unsafe
        (let
          [wait : i32 (windows-process-wait handle -1)]
          (when
            (!= wait 0)
            (if (= wait -1)
              (windows-fail
                failure
                "WaitForSingleObject"
                (windows-last-error)
                false)
              (windows-fail
                failure
                "WaitForSingleObject unexpected result"
                (windows-exit-dword->status wait)
                false))
            (windows-abort-child handle failure)
            (return false))
          true)))))

(cfg
  windows
  (unsafe
    (define (windows-wait
      [handle : i64]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (if (windows-wait-terminal handle failure)
          (windows-child-exit-code handle failure)
          0)))))

;: Observe a Win32 wait result without releasing the process handle.
(cfg
  windows
  (unsafe
    (define (windows-observe-child [handle : i64] [milliseconds : i32]) : ProcessRuntimeChildObservation
      (unsafe
        (let
          [wait : i32 (windows-process-wait handle milliseconds)]
          (cond
            [(= wait 0) (ProcessRuntimeChildExited)]
            [(and (= wait 258) (!= milliseconds -1))
              (ProcessRuntimeChildRunning)]
            [else
              (let
                [failure : ProcessWindowsFailure
                  (ProcessWindowsFailure "" 0 false "" 0)]
                (windows-fail
                  (&mut failure)
                  (if (= wait -1)
                    "WaitForSingleObject"
                    "WaitForSingleObject unexpected result")
                  (if (= wait -1)
                    (windows-last-error)
                    (windows-exit-dword->status wait))
                  false)
                (match (windows-failure-error (& failure))
                  [(ProcessRuntimeWaitFailed message)
                    (ProcessRuntimeChildObservationFailed message false)]
                  [_
                    (ProcessRuntimeChildObservationFailed
                      "process: native wait failed"
                      false)]))]))))))

;: Open stdio, spawn, and release the initial thread and parent-side reader.
(cfg
  windows
  (unsafe
    (define (windows-spawn
      [command : (& ProcessRuntimeCommand)]
      [capture? : bool]
      [state : (&mut ProcessWindowsSpawn)]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (when
          (and
            (windows-prepare-stdio
              state
              failure
              (maybe-present? (command-stdin command))
              capture?
              command.inherit-stdout-to-stderr
              false)
            (windows-create command 0 state.stdout state.stderr state failure))
          (windows-close-owned
            (&mut state.thread)
            failure
            "CloseHandle(thread)"))
        ;; Closing our reader lets the child close its end independently.
        (windows-close-owned
          (&mut state.stdin-read)
          failure
          "CloseHandle(stdin reader)")))))

;; Job handles are non-inheritable and are never included in the stdio allowlist.
(cfg
  windows
  (unsafe
    (extern (win-create-job [security : i64] [name : i64]) : i64 (:symbol "CreateJobObjectA"))))

(cfg
  windows
  (unsafe
    (extern (win-set-job-information
      [job : i64]
      [class : i32]
      [value : i64]
      [size : i32]) : i32 (:symbol "SetInformationJobObject"))))

(cfg
  windows
  (unsafe
    (extern (win-reopen-file
      [file : i64]
      [access : u32]
      [share : i32]
      [flags : i32]) : i64 (:symbol "ReOpenFile"))))

(cfg
  windows
  (unsafe
    (extern (win-resume-thread [handle : i64]) : i32 (:symbol "ResumeThread"))))

(cfg
  windows
  (unsafe
    (extern (win-terminate-job [job : i64] [exit-code : i32]) : i32 (:symbol "TerminateJobObject"))))

(cfg
  windows
  (unsafe
    (extern (win-query-job-information
      [job : i64]
      [class : i32]
      [value : i64]
      [size : i32]
      [returned : i64]) : i32 (:symbol "QueryInformationJobObject"))))

(cfg
  windows
  (unsafe
    (extern (win-job-tick-count) : u64 (:symbol "GetTickCount64"))))

(cfg
  windows
  (unsafe
    (extern (win-open-job-member [access : i32] [inherit : i32] [pid : i32]) : i64 (:symbol "OpenProcess"))))

(cfg
  windows
  (unsafe
    (extern (win-is-process-in-job
      [process : i64]
      [job : i64]
      [inside : (MutPtr i32)]) : i32 (:symbol "IsProcessInJob"))))

;: Configure kill-on-close and, during teardown, the active-process limit.
(cfg
  windows
  (unsafe
    (define (windows-set-job-limit [job : i64] [flags : u64]) : i32
      (unsafe
        (let
          [limits : (Array u64 18) (make-array u64 18)]
          ;; JobObjectExtendedLimitInformation. LimitFlags is the DWORD at
          ;; offset 16, and ActiveProcessLimit stays zero for a sealed Job.
          (set! (array-ref limits 2) flags)
          (win-set-job-information
            job
            9
            (cast (ptr->int (__tl_array-data limits)) : i64)
            144))))))

(cfg
  windows
  (unsafe
    (define (windows-job-time-left [started : u64]) : i32
      (unsafe
        (let
          [elapsed : u64 (- (win-job-tick-count) started)]
          (if (>= elapsed 5000)
            0
            (cast (- 5000 elapsed) : i32)))))))

;: Get member PIDs before TerminateJobObject can remove them from accounting.
(cfg
  windows
  (unsafe
    (define (windows-job-member-list
      [job : i64]
      [started : u64]
      [failure : (&mut ProcessWindowsFailure)]) : (__tl_dyn-array u64)
      (unsafe
        (let
          [capacity : i64 16]
          [members : (__tl_dyn-array u64) (__tl_make-array u64 (+ capacity 1))]
          (while (> (windows-job-time-left started) 0)
            (let
              [ok : i32
                (if (cfg
                  process-windows-test-hooks
                  (windows-test-take 50)
                  false)
                  0
                  (win-query-job-information
                    job
                    3
                    (array-u64-addr (& members))
                    (cast (* (+ capacity 1) 8) : i32)
                    0))]
              [code : i64
                (if (= ok 0)
                  (windows-last-error)
                  0)]
              [assigned : i64 (cast (cast (array-ref members 0) : u32) : i64)]
              [listed : i64 (cast (shr (array-ref members 0) 32) : i64)]
              (when
                (and (!= ok 0) (= listed assigned) (<= listed capacity))
                (return members))
              (cond
                [(and
                  (or (!= ok 0) (= code 234))
                  (> assigned capacity)
                  (< assigned 0x0fffffff))
                  (set! capacity assigned)
                  (set! members (__tl_make-array u64 (+ capacity 1)))]
                [(and
                    (or (!= ok 0) (= code 234))
                    (<= assigned capacity)
                    (<= listed capacity))
                  ;; A departure can change the count while the list is filled.
                  (win-sleep 1)]
                [else
                  (windows-cleanup-failed
                    failure
                    "QueryInformationJobObject(process IDs)"
                    (if (= code 0)
                      13
                      code))
                  (return (__tl_make-array u64 0))])))
          (windows-cleanup-failed failure "Job process ID drain" 258)
          (__tl_make-array u64 0))))))

(cfg
  windows
  (unsafe
    (define (windows-close-job-member
      [member : i64]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (when
          (and (!= member 0) (= (win-close-handle member) 0))
          (windows-cleanup-failed
            failure
            "CloseHandle(job member)"
            (windows-last-error)))))))

;: Pin the process identity before termination. A PID that disappeared can
;: be skipped, and a reused PID must never make us wait for another Job.
(cfg
  windows
  (unsafe
    (define (windows-pin-job-member
      [job : i64]
      [pid : i32]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (let
          [member : i64
            (if (cfg process-windows-test-hooks (windows-test-take 52) false)
              0
              (win-open-job-member 0x100400 0 pid))]
          (when
            (= member 0)
            (let
              [code : i64 (windows-last-error)]
              (unless
                (= code 87)
                (windows-cleanup-failed failure "OpenProcess(job member)" code))
              (return
                (if (= code 87)
                  0
                  -1))))
          (let
            [inside : i32 0]
            (cond
              [(= (win-is-process-in-job member job (ptr-addr-of inside)) 0)
                (windows-cleanup-failed
                  failure
                  "IsProcessInJob"
                  (windows-last-error))
                (windows-close-job-member member failure)
                -1]
              [(!= inside 0) member]
              [else
                (windows-close-job-member member failure)
                0])))))))

(cfg
  windows
  (unsafe
    (define (windows-free-job-members
      [block : (MutPtr i64)]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (when
          (=
            (win-heap-free
              (win-get-process-heap)
              0
              (ptr-cast block : (MutPtr ProcessWindowsStdin)))
            0)
          (windows-cleanup-failed
            failure
            "HeapFree(job members)"
            (windows-last-error)))))))

;: The heap block is owned by the claim across retries. Slot zero counts
;: members. A cleared slot has already been waited and closed.
(cfg
  windows
  (unsafe
    (define (windows-finish-job-drain
      [job : i64]
      [pending : (&mut i64)]
      [started : u64]
      [consuming? : bool]
      [failure : (&mut ProcessWindowsFailure)]) : bool
      (unsafe
        (let
          [block : (MutPtr i64)
            (int->ptr (cast (deref pending) : u64) : (MutPtr i64))]
          [count : i64 (ptr-read (ptr-cast block : (Ptr i64)))]
          [accounting : (Array u64 6) (make-array u64 6)]
          [address : i64 (cast (ptr->int (__tl_array-data accounting)) : i64)]
          (for [i (iterator.range 1 (+ count 1))]
            (let
              [slot : (MutPtr i64) (ptr-offset block i)]
              [member : i64 (ptr-read (ptr-cast slot : (Ptr i64)))]
              (when
                (!= member 0)
                (while true
                  (let
                    [wait : i32
                      (if (cfg
                        process-windows-test-hooks
                        (windows-test-take 48)
                        false)
                        258
                        (win-wait-single
                          member
                          (if consuming?
                            -1
                            (windows-job-time-left started))))]
                    (when (= wait 0) (break))
                    (windows-cleanup-failed
                      failure
                      "WaitForSingleObject(job member)"
                      (if (= wait -1)
                        (windows-last-error)
                        (cast wait : i64)))
                    (unless consuming? (return false))
                    (win-sleep 10)))
                (ptr-write! slot 0)
                (windows-close-job-member member failure))))
          (while true
            (cond
              [(= (win-query-job-information job 1 address 48 0) 0)
                (windows-cleanup-failed
                  failure
                  "QueryInformationJobObject"
                  (windows-last-error))
                (unless consuming? (return false))]
              [(= (cast (array-ref accounting 5) : u32) 0) (break)]
              [(and (not consuming?) (= (windows-job-time-left started) 0))
                (windows-cleanup-failed failure "Job active process drain" 258)
                (return false)]
              [else unit])
            (win-sleep 1))
          (windows-free-job-members block failure)
          (set! (deref pending) 0)
          true)))))

(cfg
  windows
  (unsafe
    (define (windows-restore-job-limit
      [job : i64]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (when
          (= (windows-set-job-limit job 0x2000) 0)
          (windows-cleanup-failed
            failure
            "SetInformationJobObject(restore limits)"
            (windows-last-error)))))))

;: ActiveProcesses can reach zero before the process objects are signaled.
;: Pin listed members and wait on their exact handles. Capture writer exclusion
;: below independently covers inheritance concurrent with the PID query.
;: On failure the caller still owns the kill-on-close Job handle.
(cfg
  windows
  (unsafe
    (define (windows-drain-job
      [job : i64]
      [pending : (&mut i64)]
      [recoverable? : bool]
      [consuming? : bool]
      [failure : (&mut ProcessWindowsFailure)]) : bool
      (unsafe
        (let
          [accounting : (Array u64 6) (make-array u64 6)]
          [address : i64 (cast (ptr->int (__tl_array-data accounting)) : i64)]
          [sealed? : bool false]
          (while true
            (let
              [started : u64 (win-job-tick-count)]
              (when
                (!= (deref pending) 0)
                (return
                  (windows-finish-job-drain
                    job
                    pending
                    started
                    consuming?
                    failure)))
              (when
                (=
                  (if (cfg
                    process-windows-test-hooks
                    (windows-test-take 45)
                    false)
                    0
                    (win-query-job-information job 1 address 48 0))
                  0)
                (windows-cleanup-failed
                  failure
                  "QueryInformationJobObject"
                  (windows-last-error))
                (when
                  (= (win-query-job-information job 1 address 48 0) 0)
                  (unless consuming? (return false))
                  (win-sleep 10)
                  (continue)))
              ;; JobObjectBasicAccountingInformation.ActiveProcesses is the DWORD at offset 40.
              (when (= (cast (array-ref accounting 5) : u32) 0) (return true))
              (when
                (cfg process-windows-test-hooks (windows-test-take 44) false)
                (let
                  [code : i64 (windows-last-error)]
                  (when
                    recoverable?
                    (windows-fail failure "TerminateJobObject" code false)
                    (return false))
                  (windows-cleanup-failed failure "TerminateJobObject" code)))
              (unless
                sealed?
                (when
                  (= (windows-set-job-limit job 0x2008) 0)
                  (windows-fail
                    failure
                    "SetInformationJobObject(active process limit)"
                    (windows-last-error)
                    false)
                  (unless consuming? (return false))
                  (win-sleep 10)
                  (continue))
                (set! sealed? true))
              (let
                [members : (__tl_dyn-array u64)
                  (windows-job-member-list job started failure)]
                (when
                  (= (array-length members) 0)
                  (when recoverable? (windows-restore-job-limit job failure))
                  (unless consuming? (return false))
                  (win-sleep 10)
                  (continue))
                (let
                  [count : i64 (cast (shr (array-ref members 0) 32) : i64)]
                  [block : (MutPtr i64)
                    (if (cfg
                      process-windows-test-hooks
                      (windows-test-take 51)
                      false)
                      (int->ptr (cast 0 : u64) : (MutPtr i64))
                      (ptr-cast
                        (win-heap-alloc
                          (win-get-process-heap)
                          8
                          (* 8 (+ count 1)))
                        : (MutPtr i64)))]
                  (when
                    (= (ptr->int block) 0)
                    (windows-cleanup-failed failure "HeapAlloc(job members)" 8)
                    (when recoverable? (windows-restore-job-limit job failure))
                    (unless consuming? (return false))
                    (win-sleep 10)
                    (continue))
                  (ptr-write! block count)
                  (let
                    [complete? : bool true]
                    (for [i (iterator.range 1 (+ count 1))]
                      (let
                        [member : i64
                          (windows-pin-job-member
                            job
                            (cast (array-ref members i) : i32)
                            failure)]
                        (if (< member 0)
                          (set! complete? false)
                          (ptr-write! (ptr-offset block i) member))))
                    (let
                      [terminated? : bool
                        (and complete? (!= (win-terminate-job job 1) 0))]
                      (when
                        (and complete? (not terminated?))
                        (let
                          [code : i64 (windows-last-error)]
                          (if recoverable?
                            (windows-fail
                              failure
                              "TerminateJobObject"
                              code
                              false)
                            (begin
                              (windows-cleanup-failed
                                failure
                                "TerminateJobObject"
                                code)
                              (set!
                                terminated?
                                (!= (win-terminate-job job 1) 0))))))
                      (unless
                        terminated?
                        (when
                          recoverable?
                          (windows-restore-job-limit job failure))
                        (for [i (iterator.range 1 (+ count 1))]
                          (windows-close-job-member
                            (ptr-read
                              (ptr-cast (ptr-offset block i) : (Ptr i64)))
                            failure))
                        (windows-free-job-members block failure)
                        (unless consuming? (return false))
                        (win-sleep 10)
                        (continue))
                      (set! (deref pending) (cast (ptr->int block) : i64))
                      (return
                        (windows-finish-job-drain
                          job
                          pending
                          started
                          consuming?
                          failure))))))))
          false)))))

;: ReOpenFile creates a separate writable file object for the child. The
;: parent's read handle remains private and carries delete-on-close.
(cfg
  windows
  (unsafe
    (define (windows-capture-writer
      [reader : i64]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (let
          [writer : i64 (win-reopen-file reader 0xc0000000 5 0)]
          (when
            (= writer -1)
            (windows-fail
              failure
              "ReOpenFile(capture writer)"
              (windows-last-error)
              true)
            (return 0))
          (when
            (= (win-set-handle-information writer 1 1) 0)
            (windows-fail
              failure
              "SetHandleInformation(capture writer)"
              (windows-last-error)
              true)
            (windows-close-owned
              (&mut writer)
              failure
              "CloseHandle(capture writer)"))
          writer)))))

;: JOB_LIST assigns the new process during CreateProcess itself. The owner's
;: private kill-on-close handle protects even a never-resumed initial thread.
(cfg
  windows
  (unsafe
    (define (windows-spawn-contained
      [command : (& ProcessRuntimeCommand)]
      [section : i64]
      [state : (&mut ProcessWindowsSpawn)]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (let
          [job : i64
            (if (cfg process-windows-test-hooks (windows-test-take 40) false)
              0
              (win-create-job 0 0))]
          (when
            (= job 0)
            (windows-fail failure "CreateJobObjectA" (windows-last-error) true)
            (return 0))
          (when
            (=
              (if (cfg process-windows-test-hooks (windows-test-take 41) false)
                0
                (windows-set-job-limit job 0x2000))
              0)
            (windows-fail
              failure
              "SetInformationJobObject"
              (windows-last-error)
              true)
            (return job))
          (when
            (windows-prepare-stdio
              state
              failure
              (maybe-present? (command-stdin command))
              true
              false
              true)
            (let
              [stdout : i64 (windows-capture-writer state.stdout failure)]
              [stderr : i64
                (if (= stdout 0)
                  0
                  (windows-capture-writer state.stderr failure))]
              (when
                (and
                  (!= stderr 0)
                  (windows-create command job stdout stderr state failure))
                (if (and
                  (>= section 0)
                  (not (harness.install-child-view section state.process)))
                  (windows-fail
                    failure
                    "NtMapViewOfSection(test harness)"
                    87
                    true)
                  (let
                    [previous : i32
                      (if (cfg
                        process-windows-test-hooks
                        (windows-test-take 43)
                        false)
                        -1
                        (win-resume-thread state.thread))]
                    (when
                      (!= previous 1)
                      (windows-fail
                        failure
                        "ResumeThread"
                        (if (= previous -1)
                          (windows-last-error)
                          (cast previous : i64))
                        true))))
                (windows-close-owned
                  (&mut state.thread)
                  failure
                  "CloseHandle(thread)"))
              (windows-close-owned
                (&mut stdout)
                failure
                "CloseHandle(stdout writer)")
              (windows-close-owned
                (&mut stderr)
                failure
                "CloseHandle(stderr writer)")))
          (windows-close-owned
            (&mut state.stdin-read)
            failure
            "CloseHandle(stdin reader)")
          job)))))

;: Close both owned capture handles, retaining earlier cleanup diagnostics.
(cfg
  windows
  (unsafe
    (define (windows-close-captures
      [stdout : (&mut i64)]
      [stderr : (&mut i64)]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (windows-close-owned stdout failure "CloseHandle(stdout)")
        (windows-close-owned stderr failure "CloseHandle(stderr)")))))

;: Release the resources that remain after spawn, including partial setup.
(cfg
  windows
  (unsafe
    (define (windows-close-spawn
      [state : (&mut ProcessWindowsSpawn)]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (windows-close-owned
          (&mut state.stdin-write)
          failure
          "CloseHandle(stdin writer)")
        (windows-close-captures (&mut state.stdout) (&mut state.stderr) failure)
        (windows-close-owned
          (&mut state.process)
          failure
          "CloseHandle(process)")))))

;: Read back settled capture and release the remaining native handles.
(cfg
  windows
  (unsafe
    (define (windows-read-and-close
      [state : (&mut ProcessWindowsSpawn)]
      [status : i64]
      [capture? : bool]
      [failure : (&mut ProcessWindowsFailure)]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [stdout : String ""]
          [stderr : String ""]
          (when
            (and capture? (= (__tl_string_length (& failure.operation)) 0))
            (set!
              stdout
              (windows-read-handle-to-string
                state.stdout
                failure
                "ReadFile(stdout)"))
            (when
              (= (__tl_string_length (& failure.operation)) 0)
              (set!
                stderr
                (windows-read-handle-to-string
                  state.stderr
                  failure
                  "ReadFile(stderr)"))))
          (windows-close-spawn state failure)
          (if (and
            (= (__tl_string_length (& failure.operation)) 0)
            (= (__tl_string_length (& failure.cleanup)) 0))
            (output-ok status stdout stderr)
            (output-error (windows-failure-error failure))))))))

;: Finish a direct child. Callers may discard output without allocating strings.
(cfg
  windows
  (unsafe
    (define (windows-finish
      [state : (&mut ProcessWindowsSpawn)]
      [capture? : bool]
      [exited? : bool]
      [failure : (&mut ProcessWindowsFailure)]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [status : i64
            (cond
              [(= state.process 0) 0]
              [exited? (windows-child-exit-code state.process failure)]
              [else (windows-wait state.process failure)])]
          (windows-read-and-close
            state
            status
            (and capture? (!= state.process 0))
            failure))))))

;: Run the checked synchronous lifecycle with stdin borrowed from the command.
(cfg
  windows
  (unsafe
    (define (windows-run
      [command : (& command ProcessRuntimeCommand)]
      [capture? : bool]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [state : ProcessWindowsSpawn (ProcessWindowsSpawn 0 0 0 0 0 0)]
          [failure : ProcessWindowsFailure
            (ProcessWindowsFailure "" 0 false "" 0)]
          [input : (& command ProcessRuntimeMaybeString)
            (command-stdin command)]
          (windows-spawn command capture? (&mut state) (&mut failure))
          (when
            (!= state.process 0)
            (when
              (!= state.stdin-write 0)
              (windows-write-stdin
                state.stdin-write
                state.process
                (addr->ptr (maybe-data-addr input))
                (maybe-len input)
                (&mut failure)))
            (windows-close-owned
              (&mut state.stdin-write)
              (&mut failure)
              "CloseHandle(stdin writer)"))
          (windows-finish (&mut state) capture? false (&mut failure)))))))

;: Pump the configured pipe using only heap state, stack locals and static
;: diagnostic strings. EOF is delivered before the thread reports completion.
(cfg
  windows
  (unsafe
    (define (windows-stdin-worker [context : i64]) : i64
      (unsafe
        (let
          [pump : (MutPtr ProcessWindowsStdin)
            (int->ptr context : (MutPtr ProcessWindowsStdin))]
          [writer : i64 (deref pump).writer]
          [failure : ProcessWindowsFailure
            (ProcessWindowsFailure "" 0 false "" 0)]
          (windows-write-stdin
            writer
            (deref pump).process
            (ptr-cast (ptr-offset pump 1) : (Ptr u8))
            (deref pump).size
            (&mut failure))
          (windows-close-owned
            (&mut writer)
            (&mut failure)
            "CloseHandle(stdin writer)")
          (set! (deref pump).failure failure)
          1)))))

;: Free a worker's own heap allocation after its last access.
(cfg
  windows
  (unsafe
    (define (windows-free-stdin
      [pump : (MutPtr ProcessWindowsStdin)]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (when
          (= (win-heap-free (win-get-process-heap) 0 pump) 0)
          (windows-cleanup-failed
            failure
            "HeapFree(stdin)"
            (windows-last-error)))))))

;: Launch a writer for nonempty configured stdin. The state keeps ownership
;: of the writer unless the thread starts, in which case the thread takes it.
(cfg
  windows
  (unsafe
    (define (windows-start-stdin
      [state : (&mut ProcessWindowsSpawn)]
      [input : (& ProcessRuntimeMaybeString)]
      [failure : (&mut ProcessWindowsFailure)]) : i64
      (unsafe
        (let
          [size : i64 (maybe-len input)]
          (when
            (= size 0)
            (windows-close-owned
              (&mut state.stdin-write)
              failure
              "CloseHandle(stdin writer)")
            (return 0))
          (let
            [header : i64 (comptime (size-of (type ProcessWindowsStdin)))]
            [pump : (MutPtr ProcessWindowsStdin)
              (win-heap-alloc (win-get-process-heap) 0 (+ header size))]
            (when
              (ptr-null? pump)
              ;; HeapAlloc does not set last error.
              (windows-fail failure "HeapAlloc(stdin)" 8 true)
              (return 0))
            (ptr-write!
              pump
              (ProcessWindowsStdin
                0
                0
                state.stdin-write
                state.process
                size
                (ProcessWindowsFailure "" 0 false "" 0)))
            (string.string-runtime-copy-bytes!
              (ptr-cast (ptr-offset pump 1) : (MutPtr u8))
              (addr->ptr (maybe-data-addr input))
              size)
            (let
              [context : i64 (cast (ptr->int pump) : i64)]
              [worker : i64
                (if (cfg
                  process-windows-test-hooks
                  (windows-test-take 30)
                  false)
                  0
                  (thread.thread-windows-start-native
                    (lambda ([worker-context : i64]) : i64
                      (unsafe
                        (windows-stdin-worker worker-context)))
                    context
                    context))]
              (when
                (= worker 0)
                (windows-fail
                  failure
                  "CreateThread(stdin)"
                  (windows-last-error)
                  true)
                (windows-free-stdin pump failure)
                (return 0))
              (set! state.stdin-write 0)
              (set! (deref pump).thread worker)
              context)))))))

;: Join before closing either handle the worker can use. The trampoline
;: stores completion after the last callback access, even if the wait fails.
(cfg
  windows
  (unsafe
    (define (windows-join-stdin
      [context : i64]
      [failure : (&mut ProcessWindowsFailure)]) : unit
      (unsafe
        (when (= context 0) (return unit))
        (let
          [pump : (MutPtr ProcessWindowsStdin)
            (int->ptr context : (MutPtr ProcessWindowsStdin))]
          [worker : i64 (deref pump).thread]
          [wait : i32
            (if (cfg process-windows-test-hooks (windows-test-take 31) false)
              -1
              (win-wait-single worker -1))]
          [code : i64
            (if (= wait -1)
              (windows-last-error)
              (windows-exit-dword->status wait))]
          (when
            (!= wait 0)
            (while (= (atomic-load (ptr-cast pump : (MutPtr i64))) 0)
              (win-sleep 1)))
          (let
            [worker-failure : ProcessWindowsFailure (deref pump).failure]
            (when
              (!= (__tl_string_length (& worker-failure.operation)) 0)
              (windows-fail
                failure
                worker-failure.operation
                worker-failure.code
                worker-failure.spawn?))
            (when
              (!= (__tl_string_length (& worker-failure.cleanup)) 0)
              (windows-cleanup-failed
                failure
                worker-failure.cleanup
                worker-failure.cleanup-code)))
          (when
            (!= wait 0)
            (windows-fail
              failure
              "WaitForSingleObject(stdin worker)"
              code
              false))
          (windows-close-owned
            (&mut worker)
            failure
            "CloseHandle(stdin worker)")
          (windows-free-stdin pump failure))))))

;: Reserve before any native preparation, and publish only a complete child.
(cfg
  windows
  (unsafe
    (define (windows-start-reserved
      [reservation : (&mut ProcessRuntimeChild)]
      [command : (& ProcessRuntimeCommand)]
      [contained? : bool]
      [section : i64]) : ResultProcessRuntimeChild
      (unsafe
        (let
          [state : ProcessWindowsSpawn (ProcessWindowsSpawn 0 0 0 0 0 0)]
          [failure : ProcessWindowsFailure
            (ProcessWindowsFailure "" 0 false "" 0)]
          [stdin-context : i64 0]
          [job : i64 0]
          (if contained?
            (set!
              job
              (windows-spawn-contained
                command
                section
                (&mut state)
                (&mut failure)))
            (windows-spawn command true (&mut state) (&mut failure)))
          (when
            (and
              (!= state.stdin-write 0)
              (= (__tl_string_length (& failure.cleanup)) 0)
              (= (__tl_string_length (& failure.operation)) 0))
            (set!
              stdin-context
              (windows-start-stdin
                (&mut state)
                (command-stdin command)
                (&mut failure))))
          (if (and
            (!= state.process 0)
            (= (__tl_string_length (& failure.operation)) 0)
            (= (__tl_string_length (& failure.cleanup)) 0))
            (child-ok
              reservation
              state.process
              state.stdout
              state.stderr
              stdin-context
              job
              section)
            (begin
              (let
                [pending : i64 0]
                [members-drained? : bool
                  (and
                    (!= state.process 0)
                    (!= job 0)
                    (windows-drain-job
                      job
                      (&mut pending)
                      false
                      true
                      (&mut failure)))]
                (windows-close-owned
                  (&mut job)
                  (&mut failure)
                  "CloseHandle(job)")
                (when
                  (and (!= state.process 0) (not members-drained?))
                  (windows-abort-child state.process (&mut failure))))
              (windows-close-spawn (&mut state) (&mut failure))
              (child-error (windows-failure-error (& failure))))))))))

(cfg
  windows
  (unsafe
    (define (windows-start
      [command : (& ProcessRuntimeCommand)]
      [contained? : bool]) : ResultProcessRuntimeChild
      (unsafe
        (let
          [error : ProcessRuntimeMaybeString (windows-cmdline-error command)]
          (when
            error.present
            (return (child-error (ProcessRuntimeInvalidCommand error.value))))
          (match (process-runtime-child-reserve)
            [(ProcessRuntimeChildRegistryExhausted)
              (child-spawn-failed
                "process: child capability registry exhausted")]
            [(ProcessRuntimeChildReserved child)
              (with
                ([reservation child cleanup-process-runtime-child])
                (windows-start-reserved
                  (&mut reservation)
                  command
                  contained?
                  -1))]))))))

;: ReOpenFile on the same file without FILE_SHARE_WRITE conflicts with every
;: outstanding write open or writable mapping. Retain this sharing mode
;: through readback. A timeout or other failure suppresses both captures.
(cfg
  windows
  (unsafe
    (define (windows-seal-capture
      [reader : (&mut i64)]
      [stream : ProcessCaptureStream]
      [started : u64]
      [failure : (&mut ProcessWindowsFailure)]) : ProcessWindowsCaptureProtection
      (unsafe
        (while true
          (let
            [sealed : i64 (win-reopen-file (deref reader) 0x80000000 5 0)]
            (when
              (!= sealed -1)
              (windows-close-owned reader failure "CloseHandle(capture reader)")
              (set! (deref reader) sealed)
              ;; A shared byte-range lock explicitly denies writes over the
              ;; entire signed file-offset range, including beyond current EOF.
              ;; File sharing above also excludes writable mapped views, which
              ;; do not participate in byte-range locking.
              (let
                [offset : (Array u8 32) (make-array u8 32)]
                (when
                  (=
                    (if (cfg
                      process-windows-test-hooks
                      (windows-test-take 47)
                      false)
                      0
                      (fs.fs-win-lock-file-ex
                        sealed
                        1
                        0
                        -1
                        0x7fffffff
                        (__tl_array-data offset)))
                    0)
                  (let
                    [code : i64 (windows-last-error)]
                    (windows-fail failure "LockFileEx(capture)" code false)
                    (return
                      (CaptureProtectionFailed
                        stream
                        (CaptureLockFailed (neg code)))))))
              (return (CaptureProtected)))
            (let
              [code : i64 (windows-last-error)]
              (when
                (or (!= code 32) (= (windows-job-time-left started) 0))
                (windows-fail
                  failure
                  "ReOpenFile(exclude capture writers)"
                  code
                  false)
                (return
                  (CaptureProtectionFailed
                    stream
                    (CaptureWriterExclusionFailed (neg code)))))))
          (win-sleep 1))
        (CaptureProtected)))))

;: Finalize the Job only after member drain has been confirmed. The process
;: handle stays live until the stdin worker has stopped using it.
(cfg
  windows
  (unsafe
    (define (windows-release-contained
      [claim : (&mut ProcessRuntimeChildClaim)]
      [exited? : bool]
      [failure : (&mut ProcessWindowsFailure)]) : ProcessRuntimeContainedSettlement
      (unsafe
        (let
          [job : i64 claim.containment]
          [process : i64 claim.pid]
          [status : i64 0]
          (windows-close-owned (&mut job) failure "CloseHandle(job)")
          (set!
            status
            (if exited?
              (windows-child-exit-code process failure)
              (windows-wait process failure)))
          (windows-join-stdin claim.stdin-context failure)
          (windows-close-owned (&mut process) failure "CloseHandle(process)")
          (when
            (>= claim.harness-section 0)
            (let
              [section : i64 claim.harness-section]
              (windows-close-owned
                (&mut section)
                failure
                "CloseHandle(test harness)")))
          (let
            [protection : ProcessWindowsCaptureProtection
              (if (and
                (= (__tl_string_length (& failure.operation)) 0)
                (= (__tl_string_length (& failure.cleanup)) 0))
                (let
                  [started : u64 (win-job-tick-count)]
                  (match (windows-seal-capture
                    (&mut claim.stdout-handle)
                    (CaptureStdout)
                    started
                    failure)
                    [(CaptureProtected)
                      (windows-seal-capture
                        (&mut claim.stderr-handle)
                        (CaptureStderr)
                        started
                        failure)]
                    [(CaptureProtectionFailed stream cause)
                      (CaptureProtectionFailed stream cause)]))
                (CaptureProtected))]
            (when
              (and
                (= (__tl_string_length (& failure.operation)) 0)
                (= (__tl_string_length (& failure.cleanup)) 0))
              (return (ProcessRuntimeContainedSettled status)))
            (windows-close-captures
              (&mut claim.stdout-handle)
              (&mut claim.stderr-handle)
              failure)
            (let
              [error : ProcessRuntimeError (windows-failure-error failure)]
              (match protection
                [(CaptureProtectionFailed stream cause)
                  (ProcessRuntimeContainedProtectionFailed stream cause error)]
                [(CaptureProtected)
                  (ProcessRuntimeContainedSettlementFailed error true)]))))))))

(cfg
  windows
  (unsafe
    (define (windows-finalize-contained
      [claim : (&mut ProcessRuntimeChildClaim)]
      [exited? : bool]
      [drained? : bool]
      [consuming? : bool]
      [failure : (&mut ProcessWindowsFailure)]) : ProcessRuntimeContainedSettlement
      (unsafe
        (let
          [members-drained? : bool
            (or
              drained?
              (windows-drain-job
                claim.containment
                (&mut claim.pending-drain)
                false
                consuming?
                failure))]
          (unless
            members-drained?
            (return
              (ProcessRuntimeContainedSettlementFailed
                (windows-failure-error failure)
                false)))
          (windows-release-contained claim exited? failure))))))

(cfg
  windows
  (unsafe
    (define (windows-settle-contained
      [claim : (&mut ProcessRuntimeChildClaim)]
      [force? : bool]) : ProcessRuntimeContainedSettlement
      (unsafe
        (let
          [failure : ProcessWindowsFailure
            (ProcessWindowsFailure "" 0 false "" 0)]
          [drain? : bool
            (or
              force?
              (and (capture-bounded? claim) (!= claim.pending-drain 0)))]
          (when
            drain?
            (unless
              (windows-drain-job
                claim.containment
                (&mut claim.pending-drain)
                true
                false
                (&mut failure))
              (return
                (ProcessRuntimeContainedSettlementFailed
                  (windows-failure-error (& failure))
                  false))))
          (match (windows-observe-child claim.pid -1)
            [(ProcessRuntimeChildExited)
              (windows-finalize-contained
                claim
                true
                drain?
                false
                (&mut failure))]
            [(ProcessRuntimeChildObservationFailed message _)
              (ProcessRuntimeContainedSettlementFailed
                (ProcessRuntimeWaitFailed message)
                false)]
            [(ProcessRuntimeChildRunning)
              (ProcessRuntimeContainedSettlementFailed
                (ProcessRuntimeWaitFailed
                  "process: contained leader remained live")
                false)]))))))

(cfg
  windows
  (unsafe
    (define (windows-read-settled-contained
      [claim : (& ProcessRuntimeChildClaim)]
      [status : i64]
      [capture? : bool]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [state : ProcessWindowsSpawn
            (ProcessWindowsSpawn
              0
              0
              claim.stdout-handle
              claim.stderr-handle
              0
              0)]
          [failure : ProcessWindowsFailure
            (ProcessWindowsFailure "" 0 false "" 0)]
          (windows-read-and-close (&mut state) status capture? (&mut failure)))))))

;: The stdin worker uses the process handle until its last callback access.
(cfg
  windows
  (unsafe
    (define (windows-finish-child
      [claim : (& ProcessRuntimeChildClaim)]
      [capture? : bool]
      [exited? : bool]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [state : ProcessWindowsSpawn
            (ProcessWindowsSpawn
              0
              0
              claim.stdout-handle
              claim.stderr-handle
              claim.pid
              0)]
          [failure : ProcessWindowsFailure
            (ProcessWindowsFailure "" 0 false "" 0)]
          (windows-join-stdin claim.stdin-context (&mut failure))
          (windows-finish (&mut state) capture? exited? (&mut failure)))))))

;: Consume an issued Windows child exactly once, optionally discarding output.
(cfg
  windows
  (unsafe
    (define (windows-wait-child
      [authority : (Box i64)]
      [capture? : bool]
      [force? : bool]) : ResultProcessRuntimeOutput
      (unsafe
        (let
          [claim : ProcessRuntimeChildClaim
            (process-runtime-child-claim authority)]
          (cond
            [(not claim.ok)
              (output-wait-failed
                "process: invalid or consumed child capability")]
            [(= claim.containment 0)
              (windows-finish-child (& claim) capture? false)]
            [else
              (let
                [failure : ProcessWindowsFailure
                  (ProcessWindowsFailure "" 0 false "" 0)]
                [exited? : bool
                  (and
                    (not force?)
                    (not (capture-bounded? (& claim)))
                    (windows-wait-terminal claim.pid (&mut failure)))]
                (match (windows-finalize-contained
                  (&mut claim)
                  exited?
                  false
                  true
                  (&mut failure))
                  [(ProcessRuntimeContainedSettled status)
                    (windows-read-settled-contained
                      (& claim)
                      status
                      (and capture? (not (capture-bounded? (& claim)))))]
                  [(ProcessRuntimeContainedSettlementFailed error _)
                    (output-error error)]
                  [(ProcessRuntimeContainedProtectionFailed _ _ error)
                    (output-error error)]))]))))))

;; ---------------------------------------------------------------------------
;; Cross-target runtime entry points consumed by tl.
;; ---------------------------------------------------------------------------
;: Run a command and capture stdout, stderr, and exit status.
;: The caller must have validated command storage, the implementation count
;: cap, and every C-string-bound field through `stdlib.process`.
(unsafe
  ;; lint-allow: function-name-case -- stable runtime ABI symbol
  (define (tl_process_output [command : ProcessRuntimeCommand]) : ResultProcessRuntimeOutput
    (unsafe
      (if (stdlib.process_runtime.command-env-policy-known? command)
        (cfg
          windows
          (let
            [error : ProcessRuntimeMaybeString
              (windows-cmdline-error (& command))]
            (if error.present
              (output-error (ProcessRuntimeInvalidCommand error.value))
              (stdlib.process_runtime.windows-run (& command) true)))
          (stdlib.process_runtime.linux-output command))
        (stdlib.process_runtime.output-error
          (stdlib.process_runtime.env-policy-error))))))

;: Run a command with child stdout/stderr inherited from the caller and return
;: its status with no captured output payload.
;: The same validated-command preconditions as `tl_process_output` apply.
(unsafe
  ;; lint-allow: function-name-case -- stable runtime ABI symbol
  (define (tl_process_inherit [command : ProcessRuntimeCommand]) : ResultProcessRuntimeOutput
    (unsafe
      (if (stdlib.process_runtime.command-env-policy-known? command)
        (cfg
          windows
          (let
            [error : ProcessRuntimeMaybeString
              (windows-cmdline-error (& command))]
            (if error.present
              (output-error (ProcessRuntimeInvalidCommand error.value))
              (stdlib.process_runtime.windows-run (& command) false)))
          (stdlib.process_runtime.linux-inherit command))
        (stdlib.process_runtime.output-error
          (stdlib.process_runtime.env-policy-error))))))

;: Start a command and return its issued child authority.
;: The same validated-command preconditions as `tl_process_output` apply.
(unsafe
  ;; lint-allow: function-name-case -- stable runtime ABI symbol
  (define (tl_process_start [command : ProcessRuntimeCommand]) : ResultProcessRuntimeChild
    (if (stdlib.process_runtime.command-env-policy-known? command)
      (cfg
        windows
        (unsafe
          (windows-start (& command) false))
        (unsafe
          (stdlib.process_runtime.linux-start command false)))
      (stdlib.process_runtime.child-error
        (stdlib.process_runtime.env-policy-error)))))

;: Start a validated command with owned process-tree containment.
(unsafe
  (define (start-contained-command [command : ProcessRuntimeCommand]) : ResultProcessRuntimeChild
    (if (command-env-policy-known? command)
      (cfg
        windows
        (unsafe
          (windows-start (& command) true))
        (unsafe
          (linux-start command true)))
      (child-error (env-policy-error)))))

(unsafe
  (define (start-harness
    [command : ProcessRuntimeCommand]
    [channel : (&mut harness.ParentChannel)]) : ResultProcessRuntimeChild
    (unsafe
      (unless
        (command-env-policy-known? command)
        (return (child-error (env-policy-error))))
      (match (process-runtime-child-reserve)
        [(ProcessRuntimeChildRegistryExhausted)
          (child-spawn-failed "process: child capability registry exhausted")]
        [(ProcessRuntimeChildReserved child)
          (with
            ([reservation child cleanup-process-runtime-child])
            (unless
              (harness.prepare-parent-channel!
                channel
                (deref (deref (& reservation.authority))))
              (return
                (child-spawn-failed
                  "process: test harness channel setup failed")))
            (let
              [section : i64 (harness.parent-section channel)]
              [result : ResultProcessRuntimeChild
                (cfg
                  windows
                  (let
                    [error : ProcessRuntimeMaybeString
                      (windows-cmdline-error (& command))]
                    (if error.present
                      (child-error (ProcessRuntimeInvalidCommand error.value))
                      (windows-start-reserved
                        (&mut reservation)
                        (& command)
                        true
                        section)))
                  (linux-start-contained (&mut reservation) command section))]
              (when
                (match (& result)
                  [(OkProcessRuntimeChild _) true]
                  [_ false])
                (harness.transfer-section! channel))
              result))]))))

;: Wait for an issued child authority and collect its captured output.
(unsafe
  ;; lint-allow: function-name-case -- stable runtime ABI symbol
  (define (tl_process_wait [authority : (Box i64)]) : ResultProcessRuntimeOutput
    (cfg
      windows
      (unsafe
        (windows-wait-child authority true false))
      (unsafe
        (linux-wait-owned authority false)))))

;: Acquire a terminal contained status and leave the captures for the caller.
;: The caller releases the leased registry slot according to the result.
(unsafe
  (define (process-runtime-settle-contained
    [claim : (&mut ProcessRuntimeChildClaim)]
    [force? : bool]) : ProcessRuntimeContainedSettlement
    (unsafe
      (cfg
        windows
        (windows-settle-contained claim force?)
        (linux-settle-contained claim force?)))))

;: On loss of Linux wait authority, clean up without signalling a numeric PID.
;: The caller retires the slot after native cleanup.
(unsafe
  (define (process-runtime-unwaitable-contained-error
    ;; lint-allow: unused-variable -- Only Linux loses wait authority during observation.
    [claim : (& ProcessRuntimeChildClaim)]) : ProcessRuntimeError
    (cfg
      windows
      (ProcessRuntimeWaitFailed "process: wait failed")
      (match (unsafe
        (linux-settle-unwaitable-contained claim))
        [(ProcessRuntimeContainedSettlementFailed error _) error]
        [_ (ProcessRuntimeWaitFailed "process: wait failed")]))))

;: Release the lease only after capture readback or terminal failure.
(unsafe
  (define (process-runtime-finish-contained
    [claim : (&mut ProcessRuntimeChildClaim)]
    [authority : (&mut (Box i64))]
    [force? : bool]) : ResultProcessRuntimeOutput
    (unsafe
      (match (process-runtime-settle-contained claim force?)
        [(ProcessRuntimeContainedSettled status)
          (let
            [result : ResultProcessRuntimeOutput
              (cfg
                windows
                (windows-read-settled-contained claim status true)
                (linux-read-and-close
                  claim.stdout-handle
                  claim.stderr-handle
                  status
                  true
                  (linux-failure-none)))]
            (process-runtime-child-release claim authority true)
            result)]
        [(ProcessRuntimeContainedSettlementFailed error finished?)
          (process-runtime-child-release claim authority finished?)
          (output-error error)]
        [(ProcessRuntimeContainedProtectionFailed _ _ error)
          (process-runtime-child-release claim authority true)
          (output-error error)]))))

;: Leave the bounded authority with its owner when the legacy API is called.
(unsafe
  (define (reject-legacy-capture-wait
    [claim : (& ProcessRuntimeChildClaim)]
    [authority : (&mut (Box i64))]) : ResultProcessRuntimeOutput
    (unsafe
      (process-runtime-child-release claim authority false)
      (output-error
        (ProcessRuntimeInvalidCommand
          "process: use the capture wait API for a bounded child")))))

;: A contained wait retains the owner on recoverable native failures.
(unsafe
  (define (process-runtime-wait [authority : (&mut (Box i64))]) : ResultProcessRuntimeOutput
    (unsafe
      (let
        [claim : ProcessRuntimeChildClaim
          (process-runtime-child-lease authority)]
        (cond
          [(not claim.ok)
            (output-wait-failed "process: invalid or consumed child capability")]
          [(capture-bounded? (& claim))
            (reject-legacy-capture-wait (& claim) authority)]
          [(!= claim.containment 0)
            (process-runtime-finish-contained (&mut claim) authority false)]
          [else
            (cfg
              windows
              (let
                [result : ResultProcessRuntimeOutput
                  (windows-finish-child (& claim) true false)]
                (process-runtime-child-release (& claim) authority true)
                result)
              (linux-reap-leased-child (& claim) authority 0))])))))

;: Observe within one native wait window while keeping the lease intact.
(unsafe
  (define (process-runtime-observe-window
    [claim : (& ProcessRuntimeChildClaim)]
    [milliseconds : i64]) : ProcessRuntimeChildObservation
    (unsafe
      (cfg
        windows
        (if (and (capture-bounded? claim) (!= claim.pending-drain 0))
          (ProcessRuntimeChildExited)
          (windows-observe-child
            claim.pid
            (cast (time.windows-sleep-chunk-ms milliseconds) : i32)))
        (linux-child-window claim milliseconds)))))

;: Wait until an exit is observed or the monotonic budget expires. Use elapsed
;: time so even the largest signed timeout cannot overflow a deadline.
(unsafe
  (define (process-runtime-observe-until
    [claim : (& ProcessRuntimeChildClaim)]
    [milliseconds : i64]) : ProcessRuntimeChildObservation
    (let
      [start : i64
        (if (= milliseconds 0)
          0
          (time.ms-or (time.monotonic-ms) -1))]
      [remaining : i64 milliseconds]
      (when
        (< start 0)
        (return
          (ProcessRuntimeChildObservationFailed
            "process: monotonic clock unavailable"
            false)))
      (while true
        (match (unsafe
          (process-runtime-observe-window claim remaining))
          [(ProcessRuntimeChildExited) (return (ProcessRuntimeChildExited))]
          [(ProcessRuntimeChildObservationFailed message authority-lost?)
            (return
              (ProcessRuntimeChildObservationFailed message authority-lost?))]
          [(ProcessRuntimeChildRunning)
            (when (= remaining 0) (return (ProcessRuntimeChildRunning)))])
        (let
          [now : i64 (time.ms-or (time.monotonic-ms) -1)]
          (when
            (< now start)
            (return
              (ProcessRuntimeChildObservationFailed
                "process: monotonic clock unavailable"
                false)))
          (let
            [elapsed : i64 (- now start)]
            (set!
              remaining
              (if (>= elapsed milliseconds)
                0
                (- milliseconds elapsed))))))
      (ProcessRuntimeChildRunning))))

;: Observe a leased child and finalize an observed exit. Timeout and
;: recoverable failures release only the lease, retaining the original box.
;: The caller supplies a validated nonnegative duration.
(unsafe
  (define (process-runtime-wait-for
    [authority : (&mut (Box i64))]
    [milliseconds : i64]) : ResultProcessRuntimeWaitFor
    (unsafe
      (let
        [claim : ProcessRuntimeChildClaim
          (process-runtime-child-lease authority)]
        (unless
          claim.ok
          (return
            (ProcessRuntimeWaitFinished
              (output-wait-failed
                "process: invalid or consumed child capability"))))
        (when
          (capture-bounded? (& claim))
          (return
            (ProcessRuntimeWaitFinished
              (reject-legacy-capture-wait (& claim) authority))))
        (match (process-runtime-observe-until (& claim) milliseconds)
          [(ProcessRuntimeChildExited)
            (ProcessRuntimeWaitFinished
              (if (!= claim.containment 0)
                (process-runtime-finish-contained (&mut claim) authority false)
                (cfg
                  windows
                  (let
                    [result : ResultProcessRuntimeOutput
                      (windows-finish-child (& claim) true true)]
                    (process-runtime-child-release (& claim) authority true)
                    result)
                  (linux-reap-leased-child (& claim) authority 1))))]
          [(ProcessRuntimeChildRunning)
            (process-runtime-child-release (& claim) authority false)
            (ProcessRuntimeWaitTimedOut)]
          [(ProcessRuntimeChildObservationFailed message authority-lost?)
            (ProcessRuntimeWaitFinished
              (cond
                [(not authority-lost?)
                  (process-runtime-child-release (& claim) authority false)
                  (output-wait-failed message)]
                [(!= claim.containment 0)
                  (let
                    [error : ProcessRuntimeError
                      (process-runtime-unwaitable-contained-error (& claim))]
                    (process-runtime-child-release (& claim) authority true)
                    (output-error error))]
                [else
                  (cfg
                    windows
                    (output-wait-failed message)
                    (linux-release-unwaitable-child (& claim) authority))]))])))))

;: Request termination of an owned direct child. If the request fails while
;: the process remains owned, restore the lease so the caller can retry.
(unsafe
  (define (process-runtime-terminate-and-wait [authority : (&mut (Box i64))]) : ResultProcessRuntimeOutput
    (unsafe
      (let
        [claim : ProcessRuntimeChildClaim
          (process-runtime-child-lease authority)]
        (unless
          claim.ok
          (return
            (output-wait-failed "process: invalid or consumed child capability")))
        (when
          (capture-bounded? (& claim))
          (return (reject-legacy-capture-wait (& claim) authority)))
        (when
          (!= claim.containment 0)
          (return
            (process-runtime-finish-contained (&mut claim) authority true)))
        (cfg
          windows
          (let
            [result : ResultProcessRuntimeOutput
              (let
                [code : i64 (windows-request-termination claim.pid)]
                (when
                  (!= code 0)
                  (process-runtime-child-release (& claim) authority false)
                  (let
                    [failure : ProcessWindowsFailure
                      (ProcessWindowsFailure "" 0 false "" 0)]
                    (windows-fail (&mut failure) "TerminateProcess" code false)
                    (return (output-error (windows-failure-error (& failure))))))
                (match (windows-observe-child claim.pid -1)
                  [(ProcessRuntimeChildExited)
                    (windows-finish-child (& claim) true true)]
                  [(ProcessRuntimeChildObservationFailed message _)
                    (process-runtime-child-release (& claim) authority false)
                    (return (output-wait-failed message))]
                  [(ProcessRuntimeChildRunning)
                    (process-runtime-child-release (& claim) authority false)
                    (return
                      (output-wait-failed
                        "process: process remained live after termination wait"))]))]
            (process-runtime-child-release (& claim) authority true)
            result)
          (let
            [code : i64 (linux-terminate-child claim.pid)]
            (when
              (and (< code 0) (!= code -10))
              (process-runtime-child-release (& claim) authority false)
              (return
                (linux-failure-output
                  (linux-failure-add
                    (linux-failure-none)
                    process-linux-operation-terminate
                    code))))
            (if (= code -10)
              (linux-release-unwaitable-child (& claim) authority)
              (linux-reap-leased-child (& claim) authority 0))))))))

;: Close both capture handles after quiescence, including after a failed read.
;: A readback error is primary if a close also fails.
(unsafe
  (define (finish-bounded-child-output
    [claim : (& ProcessRuntimeChildClaim)]
    [status : i64]
    [limit-observed? : bool]) : ProcessRuntimeCaptureWaitResult
    (unsafe
      (let
        [result : ProcessRuntimeCaptureWaitResult
          (read-bounded-child-output claim status limit-observed?)]
        [close : ProcessRuntimeCaptureCloseStatus
          (cfg
            windows
            (let
              [stdout : i64 claim.stdout-handle]
              [stderr : i64 claim.stderr-handle]
              [failure : ProcessWindowsFailure
                (ProcessWindowsFailure "" 0 false "" 0)]
              (windows-close-captures
                (&mut stdout)
                (&mut stderr)
                (&mut failure))
              (if (= (__tl_string_length (& failure.cleanup)) 0)
                (ProcessRuntimeCapturesClosed)
                (ProcessRuntimeCaptureCloseFailed
                  (windows-failure-error (& failure)))))
            (let
              [failure : ProcessLinuxFailure
                (linux-close-captures
                  claim.stdout-handle
                  claim.stderr-handle
                  (linux-failure-none))]
              (if (linux-failure-present? (& failure))
                (ProcessRuntimeCaptureCloseFailed
                  (ProcessRuntimeWaitFailed (linux-failure-message (& failure))))
                (ProcessRuntimeCapturesClosed))))]
        (match close
          [(ProcessRuntimeCapturesClosed) result]
          [(ProcessRuntimeCaptureCloseFailed close-error)
            (match result
              [(ProcessRuntimeCaptureWaitErr read-error)
                (ProcessRuntimeCaptureWaitErr read-error)]
              [_
                (ProcessRuntimeCaptureWaitErr
                  (ProcessRuntimeCaptureProcessFailed close-error))])])))))

(unsafe
  (define (settle-bounded-child
    [claim : (&mut ProcessRuntimeChildClaim)]
    [authority : (&mut (Box i64))]
    [force? : bool]
    [limit-observed? : bool]) : ProcessRuntimeCaptureWaitResult
    (unsafe
      (match (process-runtime-settle-contained claim force?)
        [(ProcessRuntimeContainedSettled status)
          (let
            [result : ProcessRuntimeCaptureWaitResult
              (finish-bounded-child-output claim status limit-observed?)]
            (process-runtime-child-release claim authority true)
            result)]
        [(ProcessRuntimeContainedSettlementFailed error finished?)
          (process-runtime-child-release claim authority finished?)
          (ProcessRuntimeCaptureWaitErr
            (ProcessRuntimeCaptureProcessFailed error))]
        [(ProcessRuntimeContainedProtectionFailed stream cause _)
          (process-runtime-child-release claim authority true)
          (ProcessRuntimeCaptureWaitErr
            (ProcessRuntimeCaptureReadbackFailed stream cause))]))))

;: Maximum requested native wait between samples. Scheduling and syscall
;: latency can extend the actual interval, and writers may overshoot a cap.
(define process-capture-checkpoint-ms : i64
  10)

;: A zero budget polls. Longer native waits are split at capture checkpoints.
(define (capture-checkpoint-wait-ms [remaining : i64]) : i64
  (if (> remaining process-capture-checkpoint-ms)
    process-capture-checkpoint-ms
    remaining))

(unsafe
  (define (wait-for-bounded-child
    [claim : (&mut ProcessRuntimeChildClaim)]
    [authority : (&mut (Box i64))]
    [milliseconds : i64]) : ProcessRuntimeCaptureWaitResult
    (unsafe
      (let
        [start : i64
          (if (= milliseconds 0)
            0
            (time.ms-or (time.monotonic-ms) -1))]
        [remaining : i64 milliseconds]
        (when
          (< start 0)
          (process-runtime-child-release claim authority false)
          (return
            (ProcessRuntimeCaptureWaitErr
              (ProcessRuntimeCaptureProcessFailed
                (ProcessRuntimeWaitFailed
                  "process: monotonic clock unavailable")))))
        (while true
          (match (capture-sizes claim.stdout-handle claim.stderr-handle)
            [(CaptureSizesOk sizes)
              (when
                (or
                  (> sizes.stdout-bytes (capture-stdout-cap claim))
                  (> sizes.stderr-bytes (capture-stderr-cap claim)))
                (record-child-capture-limit claim)
                (return (settle-bounded-child claim authority true true)))]
            [(CaptureSizeFailed stream code)
              (process-runtime-child-release claim authority false)
              (return
                (ProcessRuntimeCaptureWaitErr
                  (ProcessRuntimeCaptureObservationFailed stream code)))])
          (match (process-runtime-observe-window
            claim
            (capture-checkpoint-wait-ms remaining))
            [(ProcessRuntimeChildExited)
              (return (settle-bounded-child claim authority false false))]
            [(ProcessRuntimeChildRunning)
              (when
                (= remaining 0)
                (process-runtime-child-release claim authority false)
                (return (ProcessRuntimeCaptureTimeout)))]
            [(ProcessRuntimeChildObservationFailed message authority-lost?)
              (let
                [error : ProcessRuntimeError
                  (if authority-lost?
                    (process-runtime-unwaitable-contained-error claim)
                    (ProcessRuntimeWaitFailed message))]
                (process-runtime-child-release claim authority authority-lost?)
                (return
                  (ProcessRuntimeCaptureWaitErr
                    (ProcessRuntimeCaptureProcessFailed error))))])
          (let
            [now : i64 (time.ms-or (time.monotonic-ms) -1)]
            (when
              (< now start)
              (process-runtime-child-release claim authority false)
              (return
                (ProcessRuntimeCaptureWaitErr
                  (ProcessRuntimeCaptureProcessFailed
                    (ProcessRuntimeWaitFailed
                      "process: monotonic clock unavailable")))))
            (let
              [elapsed : i64 (- now start)]
              (set!
                remaining
                (if (>= elapsed milliseconds)
                  0
                  (- milliseconds elapsed))))))
        (ProcessRuntimeCaptureTimeout)))))

;: The bounded start route supplied the only policy and always owns the tree.
(unsafe
  (define (process-runtime-wait-capture
    [authority : (&mut (Box i64))]
    [milliseconds : i64]
    [force? : bool]) : ProcessRuntimeCaptureWaitResult
    (unsafe
      (let
        [claim : ProcessRuntimeChildClaim
          (process-runtime-child-lease authority)]
        (unless
          claim.ok
          (return
            (ProcessRuntimeCaptureWaitErr
              (ProcessRuntimeCaptureProcessFailed
                (ProcessRuntimeWaitFailed
                  "process: invalid or consumed child capability")))))
        (unless
          (capture-bounded? (& claim))
          (process-runtime-child-release (& claim) authority false)
          (return
            (ProcessRuntimeCaptureWaitErr
              (ProcessRuntimeCaptureProcessFailed
                (ProcessRuntimeInvalidCommand
                  "process: child was started without capture limits")))))
        (cond
          [(capture-limit-observed? (& claim))
            (settle-bounded-child (&mut claim) authority true true)]
          [force? (settle-bounded-child (&mut claim) authority true false)]
          [else (wait-for-bounded-child (&mut claim) authority milliseconds)])))))

;; ---------------------------------------------------------------------------
;; Sealed launch images.
;; ---------------------------------------------------------------------------
;: Sealed image outcome: success.
(define process-image-ok : i64
  0)

;: The host cannot provide an executable sealed image.
(define process-image-unsupported : i64
  1)

;: The selected path is not a regular file.
(define process-image-not-regular : i64
  2)

;: The selected file exceeds the caller's image byte limit.
(define process-image-too-large : i64
  3)

;: The copied length differs from the file length observed when opened.
(define process-image-short-copy : i64
  4)

;: The seals could not be applied or did not verify.
(define process-image-seal-failed : i64
  5)

;: The image is an interpreter script (`#!`), never launched from a descriptor.
(define process-image-script : i64
  6)

;: A host open, read, write or size query failed.
(define process-image-io : i64
  7)

;: The selected file has no execute permission bit.
(define process-image-not-executable : i64
  8)

;: On Windows, the selected path is not the final path of the pinned file: it
;: passes through a reparse point or is not in the normalized long form.
(define process-image-indirect-path : i64
  9)

;: Bytes copied per image read.
(define process-image-chunk-bytes : i64
  65536)

;: A sealed image handle (positive on success), or a failure kind and the
;: negative native code that caused it.
(defstruct ProcessRuntimeImage
  (handle i64)
  (failure i64)
  (code i64))

;: Bytes read back from a sealed image, or a negative native code.
(defenum ProcessRuntimeImageRead
  (:must-use)
  (ProcessRuntimeImageReadOk byte_buf.ByteBuf)
  (ProcessRuntimeImageReadErr i64))

;: `fstat` mode and size of one Linux descriptor, or a negative status.
(defstruct ProcessLinuxImageStat
  (status i64)
  (mode i64)
  (size i64))

;: A failed sealed image result of `kind` with its native `code`.
(define (image-failure [kind : i64] [code : i64]) : ProcessRuntimeImage
  (ProcessRuntimeImage -1 kind code))

;: Return whether the first two bytes of `buffer` are `#!`.
(define (image-script-prefix? [buffer : (& (__tl_dyn-array u8))] [count : i64]) : bool
  (and
    (>= count 2)
    (= (array-ref buffer 0) (cast 35 : u8))
    (= (array-ref buffer 1) (cast 33 : u8))))

;: Raw positional image read (`pread64`), with the image-read fault hook.
(unsafe
  (define (linux-raw-image-read
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [fd : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [address : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [count : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [offset : i64]) : i64
    (let
      [injected : i64 (linux-injected-result process-linux-syscall-image-read)]
      (if (!= injected process-linux-no-injection)
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 17 fd address count offset)))))))

;: Raw seal `fcntl`. `kind` names the add or verify fault hook.
(unsafe
  (define (linux-raw-image-seal
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [fd : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [command : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [seals : i64]
    [kind : i64]) : i64
    (let
      [injected : i64 (linux-injected-result kind)]
      (if (!= injected process-linux-no-injection)
        injected
        (cfg
          windows
          -38
          (unsafe
            (syscall 72 fd command seals)))))))

;: Close a descriptor owned by image construction, ignoring the result.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-image-close [fd : i64]) : unit
    (when
      (>= fd 0)
      (cfg
        windows
        unit
        (let
          [_status : i64
            (unsafe
              (syscall 3 fd))]
          unit)))))

;: Return the `fstat` mode and size of `fd`.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-image-stat [fd : i64]) : ProcessLinuxImageStat
    (cfg
      windows
      (ProcessLinuxImageStat -38 0 0)
      (unsafe
        (let
          ;; Linux x86-64 `struct stat`: st_mode at byte 24, st_size at byte 48.
          [stat : (Array i64 18) (make-array i64 18)]
          [address : i64 (cast (ptr->int (ptr-addr-of stat)) : i64)]
          [status : i64 (syscall 5 fd address)]
          (if (< status 0)
            (ProcessLinuxImageStat status 0 0)
            (ProcessLinuxImageStat
              0
              (bit-and (array-ref stat 3) 4294967295)
              (array-ref stat 6))))))))

;: Release image construction descriptors and report `kind`.
(unsafe
  (define (linux-image-fail
    [source : i64]
    [memfd : i64]
    [kind : i64]
    [code : i64]) : ProcessRuntimeImage
    (unsafe
      (linux-image-close source)
      (linux-image-close memfd))
    (image-failure kind code)))

;: Create the sealable executable memfd: `MFD_CLOEXEC | MFD_ALLOW_SEALING |
;: MFD_EXEC`, or without `MFD_EXEC` on kernels that predate it (their memfds
;: are executable unless a policy says otherwise, which the mode check
;: catches). The descriptor is kept above the standard descriptors so the
;: child's stdio wiring cannot replace it.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime helper
  (define (linux-image-memfd) : i64
    (cfg
      windows
      -38
      (unsafe
        (let
          [name : (__tl_dyn-array u8) (io.c-string "typelisp-sealed-image")]
          [address : i64 (array-u8-addr (& name))]
          [fd : i64 (linux-raw-memfd address 19)]
          (when (= fd -22) (set! fd (linux-raw-memfd address 3)))
          (if (and (>= fd 0) (< fd 3))
            (let
              [moved : i64 (syscall 72 fd 1030 3)]
              (linux-image-close fd)
              moved)
            fd))))))

;: Write all `count` bytes at `address`. Return the bytes written, which is
;: short only if the descriptor stops accepting bytes, or a negative errno.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-image-write-all [fd : i64] [address : i64] [count : i64]) : i64
    (cfg
      windows
      -38
      (unsafe
        (let
          [offset : i64 0]
          (while (< offset count)
            (let
              [written : i64 (syscall 1 fd (+ address offset) (- count offset))]
              (cond
                [(= written -4) unit]
                [(< written 0) (return written)]
                [(= written 0) (return offset)]
                [else (set! offset (+ offset written))])))
          offset)))))

;: Copy exactly `size` bytes from `source` into `memfd`, rejecting a script.
;: Return the failure kind and native code, both zero on success.
(unsafe
  (define (linux-image-copy [source : i64] [memfd : i64] [size : i64]) : ProcessRuntimeImage
    (unsafe
      (let
        [buffer : (__tl_dyn-array u8)
          (__tl_make-array u8 process-image-chunk-bytes)]
        [address : i64 (array-u8-addr (& buffer))]
        [copied : i64 0]
        [done : bool false]
        (while (not done)
          (let
            [count : i64
              (linux-raw-image-read
                source
                address
                process-image-chunk-bytes
                copied)]
            (cond
              [(= count -4) unit]
              [(< count 0) (return (image-failure process-image-io count))]
              [(= count 0) (set! done true)]
              [(> (+ copied count) size)
                (return (image-failure process-image-short-copy 0))]
              [(and (= copied 0) (image-script-prefix? (& buffer) count))
                (return (image-failure process-image-script 0))]
              [else
                (let
                  [written : i64 (linux-image-write-all memfd address count)]
                  (cond
                    [(< written 0)
                      (return (image-failure process-image-io written))]
                    [(< written count)
                      (return (image-failure process-image-short-copy 0))]
                    [else (set! copied (+ copied count))]))])))
        (if (= copied size)
          (ProcessRuntimeImage 0 process-image-ok 0)
          (image-failure process-image-short-copy 0))))))

;: Apply and verify the seals: write, grow, shrink and exec, then seal. A
;: kernel without `F_SEAL_EXEC` keeps the four-seal set.
(unsafe
  (define (linux-image-apply-seals [memfd : i64]) : ProcessRuntimeImage
    (unsafe
      (let
        [required : i64 47]
        [added : i64
          (linux-raw-image-seal
            memfd
            1033
            required
            process-linux-syscall-image-seal-add)]
        (when
          (= added -22)
          (set! required 15)
          (set!
            added
            (linux-raw-image-seal
              memfd
              1033
              required
              process-linux-syscall-image-seal-add)))
        (if (< added 0)
          (image-failure process-image-seal-failed added)
          (let
            [seals : i64
              (linux-raw-image-seal
                memfd
                1034
                0
                process-linux-syscall-image-seal-verify)]
            (cond
              [(< seals 0) (image-failure process-image-seal-failed seals)]
              [(!= (bit-and seals required) required)
                (image-failure process-image-seal-failed 0)]
              [else (ProcessRuntimeImage 0 process-image-ok 0)])))))))

;: Copy the regular file at `path` into a sealed executable memfd.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only runtime parameter
  (define (linux-image-seal [path : (& str)] [max-bytes : i64]) : ProcessRuntimeImage
    (cfg
      windows
      (image-failure process-image-unsupported -38)
      (unsafe
        (let
          [path-cstr : (__tl_dyn-array u8) (io.c-string path)]
          [source : i64 -4]
          (while (= source -4)
            (set!
              source
              ;; O_CLOEXEC | O_NONBLOCK | O_NOCTTY: a FIFO or device swapped in
              ;; cannot block the open; fstat then refuses it.
              (syscall 257 -100 (array-u8-addr (& path-cstr)) 526592 0)))
          (when (< source 0) (return (image-failure process-image-io source)))
          (let
            [facts : ProcessLinuxImageStat (linux-image-stat source)]
            (cond
              [(< facts.status 0)
                (return
                  (linux-image-fail source -1 process-image-io facts.status))]
              [(!= (bit-and facts.mode 61440) 32768)
                (return
                  (linux-image-fail source -1 process-image-not-regular 0))]
              [(= (bit-and facts.mode 73) 0)
                (return
                  (linux-image-fail source -1 process-image-not-executable 0))]
              [(> facts.size max-bytes)
                (return (linux-image-fail source -1 process-image-too-large 0))]
              [else unit])
            (let
              [memfd : i64 (linux-image-memfd)]
              (when
                (< memfd 0)
                (return
                  (linux-image-fail
                    source
                    -1
                    (if (or (= memfd -13) (= memfd -1))
                      process-image-unsupported
                      process-image-io)
                    memfd)))
              (let
                [copy : ProcessRuntimeImage
                  (linux-image-copy source memfd facts.size)]
                (when
                  (!= copy.failure process-image-ok)
                  (return
                    (linux-image-fail source memfd copy.failure copy.code)))
                (let
                  [sealed : ProcessRuntimeImage (linux-image-apply-seals memfd)]
                  (when
                    (!= sealed.failure process-image-ok)
                    (return
                      (linux-image-fail source memfd sealed.failure sealed.code)))
                  (let
                    [image : ProcessLinuxImageStat (linux-image-stat memfd)]
                    (cond
                      [(< image.status 0)
                        (linux-image-fail
                          source
                          memfd
                          process-image-io
                          image.status)]
                      [(!= image.size facts.size)
                        (linux-image-fail
                          source
                          memfd
                          process-image-short-copy
                          0)]
                      [(= (bit-and image.mode 73) 0)
                        (linux-image-fail
                          source
                          memfd
                          process-image-unsupported
                          0)]
                      [else
                        (linux-image-close source)
                        (ProcessRuntimeImage memfd process-image-ok 0)])))))))))))

;: Positional Windows read of up to `count` bytes at `offset` into `dest`.
(cfg
  windows
  (unsafe
    (define (windows-image-read-at
      [handle : i64]
      [dest : (MutPtr u8)]
      [count : i64]
      [offset : i64]) : i64
      (unsafe
        (let
          [position : i64 0]
          [read : i32 0]
          (cond
            [(=
                (win-set-file-pointer-ex handle offset (ptr-addr-of position) 0)
                0)
              (windows-capture-error)]
            [(=
                (win-read-file
                  handle
                  dest
                  (cast count : i32)
                  (ptr-addr-of read)
                  0)
                0)
              (windows-capture-error)]
            [else (cast (cast read : u32) : i64)]))))))

;: Final DOS path of an open file, with every reparse point resolved.
(cfg
  windows
  (unsafe
    (extern (win-get-final-path-name
      [handle : i64]
      [buffer : (MutPtr u16)]
      [capacity : u32]
      [flags : u32]) : u32 (:symbol "GetFinalPathNameByHandleW"))))

;: UTF-16 unit `i` of the first `count` units of `final`, or -1 past them.
(cfg
  windows
  (define (windows-final-unit
    [final : (& (__tl_dyn-array u16))]
    [count : i64]
    [i : i64]) : i64
    (if (< i count)
      (cast (array-ref final i) : i64)
      -1)))

;: Path byte `i`, ASCII case folded, with `/` read as `\`.
(cfg
  windows
  (define (windows-path-unit [path : (& str)] [i : i64]) : i64
    (let
      [byte : i64 (cast (string.string-ref path i) : i64)]
      (env-name-fold-byte
        (if (= byte 47)
          92
          byte)))))

;: Whether `count` UTF-16 units of `final`, a normalized final path from
;: `GetFinalPathNameByHandleW`, name exactly `path`. The `\\?\` prefix is
;: dropped and `\\?\UNC\` reads as `\\`; every remaining unit must be ASCII
;: and equal the path byte after ASCII case folding, with `/` read as `\`.
;: Any other spelling fails closed.
(cfg
  windows
  (define (windows-final-path-names?
    [final : (& (__tl_dyn-array u16))]
    [count : i64]
    [path : (& str)]) : bool
    (let
      [extended : bool
        (and
          (= (windows-final-unit final count 0) 92)
          (= (windows-final-unit final count 1) 92)
          (= (windows-final-unit final count 2) 63)
          (= (windows-final-unit final count 3) 92))]
      [unc : bool
        (and
          extended
          (= (windows-final-unit final count 4) 85)
          (= (windows-final-unit final count 5) 78)
          (= (windows-final-unit final count 6) 67)
          (= (windows-final-unit final count 7) 92))]
      [from : i64 (cond [unc 8] [extended 4] [else 0])]
      [lead : i64
        (if unc
          2
          0)]
      [same : bool
        (and
          (= (- count from) (- (string.string-length path) lead))
          (or
            (not unc)
            (and
              (= (windows-path-unit path 0) 92)
              (= (windows-path-unit path 1) 92))))]
      [i : i64 0]
      (while (and same (< (+ from i) count))
        (let
          [u : i64 (windows-final-unit final count (+ from i))]
          (if (and
            (< u 128)
            (= (env-name-fold-byte u) (windows-path-unit path (+ lead i))))
            (set! i (+ i 1))
            (set! same false))))
      same)))

;: Pin the file at `path` with a read handle that denies write and delete
;: sharing, so the pinned file cannot be rewritten or renamed while the
;: handle lives. The path itself can still be replaced (a POSIX-semantics
;: rename succeeds despite the handle), so callers check
;: `image-path-current?` immediately before `CreateProcess`, which resolves
;: `path` again, and after the child exits. The handle's final path must
;: equal `path`, so no reparse point lies on it when sealed.
(cfg
  windows
  (unsafe
    (define (windows-image-seal [path : (& str)] [max-bytes : i64]) : ProcessRuntimeImage
      (unsafe
        (let
          [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
          [handle : i64
            (win-create-file
              (io.array-const-ptr path-bytes)
              0x80000000
              1
              0
              3
              0x80
              0)]
          (when
            (= handle -1)
            (return (image-failure process-image-io (windows-capture-error))))
          (let
            [size : i64 -1]
            [prefix : (__tl_dyn-array u8) (__tl_make-array u8 2)]
            [final : (__tl_dyn-array u16) (__tl_make-array u16 32768)]
            [final-count : i64
              (cast
                (cast
                  (win-get-final-path-name
                    handle
                    (__tl_array-data final)
                    (cast 32768 : u32)
                    (cast 0 : u32))
                  : u32)
                : i64)]
            [failure : ProcessRuntimeImage
              (cond
                [(= final-count 0)
                  (image-failure process-image-io (windows-capture-error))]
                [(or
                    (>= final-count 32768)
                    (not (windows-final-path-names? (& final) final-count path)))
                  (image-failure process-image-indirect-path 0)]
                [(= (win-get-file-size-ex handle (ptr-addr-of size)) 0)
                  (image-failure process-image-io (windows-capture-error))]
                [(> size max-bytes) (image-failure process-image-too-large 0)]
                [(image-script-prefix?
                    (& prefix)
                    (windows-image-read-at handle (__tl_array-data prefix) 2 0))
                  (image-failure process-image-script 0)]
                [else (ProcessRuntimeImage handle process-image-ok 0)])]
            (when
              (!= failure.failure process-image-ok)
              (let
                [_closed : i32 (win-close-handle handle)]
                unit))
            failure))))))

;: Build a sealed launch image of the regular file at `path`, at most
;: `max-bytes` long. Linux copies it into a sealed executable memfd; Windows
;: pins it with a write/delete-denying handle.
(unsafe
  (define (image-seal [path : (& str)] [max-bytes : i64]) : ProcessRuntimeImage
    (unsafe
      (cfg
        windows
        (windows-image-seal path max-bytes)
        (linux-image-seal path max-bytes)))))

;: Read up to `count` bytes of a sealed image at `offset`. Fewer bytes are
;: returned only at the end of the image.
(unsafe
  (define (image-read [handle : i64] [offset : i64] [count : i64]) : ProcessRuntimeImageRead
    (unsafe
      (let
        [buffer : (__tl_dyn-array u8) (__tl_make-array u8 count)]
        [filled : i64 0]
        [done : bool (<= count 0)]
        (while (not done)
          (let
            [result : i64
              (cfg
                windows
                (windows-image-read-at
                  handle
                  (ptr-offset (__tl_array-data buffer) filled)
                  (- count filled)
                  (+ offset filled))
                (linux-raw-image-read
                  handle
                  (+ (array-u8-addr (& buffer)) filled)
                  (- count filled)
                  (+ offset filled)))]
            (cond
              [(= result -4) unit]
              [(< result 0) (return (ProcessRuntimeImageReadErr result))]
              [(= result 0) (set! done true)]
              [else
                (set! filled (+ filled result))
                (when (>= filled count) (set! done true))])))
        (ProcessRuntimeImageReadOk (byte_buf.from-array-prefix buffer filled))))))

;: Query `FILE_ID_INFO` (volume serial and 128-bit file ID) of an open file.
(cfg
  windows
  (unsafe
    (extern (win-get-file-id-info
      [file : i64]
      [class : i32]
      [buffer : (MutPtr u64)]
      [bytes : u32]) : i32 (:symbol "GetFileInformationByHandleEx"))))

;: Read the `FILE_ID_INFO` of `handle` into three words at `info`.
(cfg
  windows
  (unsafe
    (define (windows-file-id? [handle : i64] [info : (MutPtr u64)]) : bool
      (unsafe
        ;; FileIdInfo is class 18; FILE_ID_INFO is 24 bytes.
        (!=
          (win-get-file-id-info handle (cast 18 : i32) info (cast 24 : u32))
          0)))))

;: Whether `path` still names the file pinned by the sealed image `handle`.
;: Windows opens `path` afresh without following a final reparse point and
;: compares its volume serial and 128-bit file ID with the pinned handle's;
;: any failure is a mismatch. A Linux image is a sealed copy, so the launch
;: never depends on the path and this is true.
(unsafe
  (define (image-path-current?
    ;; lint-allow: unused-variable -- Windows-only image parameter
    [handle : i64]
    ;; lint-allow: unused-variable -- Windows-only image parameter
    [path : (& str)]) : bool
    (cfg
      windows
      (unsafe
        (let
          [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
          ;; FILE_READ_ATTRIBUTES, share read/write/delete, OPEN_EXISTING,
          ;; FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT.
          [fresh : i64
            (win-create-file
              (io.array-const-ptr path-bytes)
              0x80
              7
              0
              3
              0x02200000
              0)]
          (if (= fresh -1)
            false
            (let
              [pinned : (Array u64 3) (make-array u64 3)]
              [current : (Array u64 3) (make-array u64 3)]
              [read : bool
                (and
                  (windows-file-id? handle (ptr-addr-of (array-ref pinned 0)))
                  (windows-file-id? fresh (ptr-addr-of (array-ref current 0))))]
              [_closed : i32 (win-close-handle fresh)]
              (and
                read
                (= (array-ref pinned 0) (array-ref current 0))
                (= (array-ref pinned 1) (array-ref current 1))
                (= (array-ref pinned 2) (array-ref current 2)))))))
      true)))

;: Release a sealed image handle once.
(unsafe
  (define (image-close [handle : i64]) : unit
    (when
      (> handle 0)
      (cfg
        windows
        (let
          [_closed : i32
            (unsafe
              (win-close-handle handle))]
          unit)
        (unsafe
          (linux-image-close handle))))))

;: Cleanup adapter for a still-live runtime/public child authority. The registry
;: claim happens before any OS operation, so fabricated or duplicate values are
;: harmless and an issued child is reaped at most once.
(define (process-runtime-child-authority-cleanup [authority : (Box i64)]) : unit
  ;; lint-allow: unused-must-use-value -- implicit cleanup reaps the child without a caller to receive its result.
  (unsafe
    (cfg
      windows
      (windows-wait-child authority false true)
      (linux-wait-owned authority true)))
  unit)