;# stdlib/thread.tl - Native thread primitives and checked task wrappers.
;#
;# Spawn a `(-> i64 i64)` entry with a raw integer context, observe completion
;# with a bounded non-consuming wait, join, use counting semaphores, or query
;# the default worker count. Linux executables use raw
;# `clone`/`futex`/`eventfd2`. Linux shared objects require host-created
;# threads. Windows uses kernel32 `CreateThread`, `WaitForSingleObject`, and semaphores.
;#
;# Each thread has its own default arena. The raw `i64` context/result surface
;# does not transfer ownership; callers that smuggle addresses through those
;# integers remain responsible for synchronization in unsafe code.
;# Raw addresses, native handles, and the raw spawn/wait/join/semaphore
;# adapters carry declaration-level unsafe effects. The typed task APIs keep
;# that effect local: they create private result cells and register each task's
;# native handle and cells in the shared concurrency registry.
;#
;# A typed task handle carries an `(:opaque)` registry token and move-only
;# marker, so external code cannot forge a handle or read/copy its live token.
;# Every wait and join also validates the token by table lookup before touching
;# native state: a forged, stale, other-kind or already-joined token fails with
;# "thread: invalid task handle", and exactly one join of a task succeeds.
;# At most 1024 registry rows (shared with sync resources) are live at once;
;# past that, spawn fails with "thread: task registry full" before the worker
;# starts. Dropping a typed handle without joining
;# detaches its task: the worker runs to completion, and its stack, control
;# page, result cells and registry row stay reserved for the process lifetime.
;#
;# `(handle T)` emits the safe scalar task-threading surface. Generated
;# modules accept direct nullary closures whose captures are checked by the
;# structural thread-safety classifier and consume typed handles on join. The
;# concrete aggregate `spawn-*` wrappers copy current aggregate results into
;# atomic arenas that span the worker and joiner. The growable integer result
;# surface uses the owned generated `(vector i64)` family.
;#
;# Usage: `(import stdlib.thread)`
;#
;# ```typelisp run
;# ;; doctest-exit: 42
;# (import stdlib.thread)
;# (define (main) : i64
;#   (if (>= (thread.default-worker-count) 1) 42 1))
;# ```
(import stdlib.arena)
(import stdlib.comptime)
(import stdlib.concurrency_registry as registry)
(import stdlib.string)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector i64) as thread-i64-vec)

;: Opaque native thread handle plus runtime-owned join state.
(defstruct Thread
  (handle i64)
  (clear-tid-addr i64)
  (result-addr i64)
  ;; TypeLisp has no standalone `!Copy` declaration yet. A static empty String
  ;; gives the raw handle a non-cleanup-owning, structurally move-only field.
  (ownership-marker String))

;: Result returned by `spawn`.
(defenum ThreadSpawnResult
  (:must-use)
  (ThreadSpawnOk Thread)
  (ThreadSpawnErr String))

;: Result returned by `join`.
(defenum ThreadJoinResult
  (:must-use)
  (ThreadJoinOk i64)
  (ThreadJoinErr String))

;: Result returned by the non-consuming `wait-for` completion observer.
(defenum ThreadWaitResult
  (ThreadWaitReady)
  (ThreadWaitTimedOut)
  (ThreadWaitErr String))

;: Emit a generated typed handle module for scalar task result type `T`.
;:
;: Supported result types are `i64`, `bool`, and `unit`. Import each
;: instantiation with an alias and use module-relative names:
;: `(import (thread.handle i64) as thread_i64)`.
;: `Handle` carries only the task's `(:opaque)` registry token and move-only
;: marker; `task-join` also validates raw tokens as defense in depth. Wait
;: leases the registered task without consuming the handle; join consumes it.
(defmacro (handle [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var
        (comptime.string-append "stdlib.thread.generated." (type-key T)))]
    (match (type-key T)
      ["i64"
        `(begin
          (module ,module-name)
          (import stdlib.thread)
          (defstruct Handle
            (token i64 (:opaque))
            (ownership-marker String (:opaque)))
          (defenum SpawnResult
            (:must-use)
            (I64SpawnOk Handle)
            (I64SpawnErr String))
          (defenum JoinResult
            (:must-use)
            (I64JoinOk i64)
            (I64JoinErr String))
          (define (spawn [task : (-> i64)]) : SpawnResult
            (match (unsafe
              (thread.handle-spawn-i64 task))
              [(thread.ThreadTaskSpawnOk token) (I64SpawnOk (Handle token ""))]
              [(thread.ThreadTaskSpawnErr message) (I64SpawnErr message)]))
          (define (wait-for [worker : (& worker Handle)] [timeout-ms : i64]) : thread.ThreadWaitResult
            (unsafe
              (thread.task-wait-for
                worker.token
                thread.task-kind-i64
                timeout-ms)))
          (define (join [worker : Handle]) : JoinResult
            (match (unsafe
              (thread.task-join worker.token thread.task-kind-i64))
              [(thread.ThreadTaskJoinOk value _ _) (I64JoinOk value)]
              [(thread.ThreadTaskJoinErr message) (I64JoinErr message)]))
          (define (join-value-or [result : JoinResult] [fallback : i64]) : i64
            (match result
              [(I64JoinOk value) value]
              [(I64JoinErr _) fallback])))]
      ["bool"
        `(begin
          (module ,module-name)
          (import stdlib.thread)
          (defstruct Handle
            (token i64 (:opaque))
            (ownership-marker String (:opaque)))
          (defenum SpawnResult
            (:must-use)
            (BoolSpawnOk Handle)
            (BoolSpawnErr String))
          (defenum JoinResult
            (:must-use)
            (BoolJoinOk bool)
            (BoolJoinErr String))
          (define (spawn [task : (-> bool)]) : SpawnResult
            (match (unsafe
              (thread.handle-spawn-bool task))
              [(thread.ThreadTaskSpawnOk token) (BoolSpawnOk (Handle token ""))]
              [(thread.ThreadTaskSpawnErr message) (BoolSpawnErr message)]))
          (define (wait-for [worker : (& worker Handle)] [timeout-ms : i64]) : thread.ThreadWaitResult
            (unsafe
              (thread.task-wait-for
                worker.token
                thread.task-kind-bool
                timeout-ms)))
          (define (join [worker : Handle]) : JoinResult
            (match (unsafe
              (thread.task-join worker.token thread.task-kind-bool))
              [(thread.ThreadTaskJoinOk value _ _)
                (BoolJoinOk (not (= value 0)))]
              [(thread.ThreadTaskJoinErr message) (BoolJoinErr message)])))]
      ["unit"
        `(begin
          (module ,module-name)
          (import stdlib.thread)
          (defstruct Handle
            (token i64 (:opaque))
            (ownership-marker String (:opaque)))
          (defenum SpawnResult
            (:must-use)
            (UnitSpawnOk Handle)
            (UnitSpawnErr String))
          (defenum JoinResult
            (:must-use)
            (UnitJoinOk)
            (UnitJoinErr String))
          (define (spawn [task : (-> unit)]) : SpawnResult
            (match (unsafe
              (thread.handle-spawn-unit task))
              [(thread.ThreadTaskSpawnOk token) (UnitSpawnOk (Handle token ""))]
              [(thread.ThreadTaskSpawnErr message) (UnitSpawnErr message)]))
          (define (wait-for [worker : (& worker Handle)] [timeout-ms : i64]) : thread.ThreadWaitResult
            (unsafe
              (thread.task-wait-for
                worker.token
                thread.task-kind-unit
                timeout-ms)))
          (define (join [worker : Handle]) : JoinResult
            (match (unsafe
              (thread.task-join worker.token thread.task-kind-unit))
              [(thread.ThreadTaskJoinOk _ _ _) (UnitJoinOk)]
              [(thread.ThreadTaskJoinErr message) (UnitJoinErr message)])))]
      [_
        `(begin
          (module ,module-name))])))

;: Result of registering a spawned typed task: its registry token.
(defenum ThreadTaskSpawnResult
  (:must-use)
  (ThreadTaskSpawnOk i64)
  (ThreadTaskSpawnErr String))

;: Result of joining a typed task: the raw entry result, the registered typed
;: result cell (0 for scalar kinds) and the registered result arena handle.
(defenum ThreadTaskJoinResult
  (:must-use)
  (ThreadTaskJoinOk i64 i64 i64)
  (ThreadTaskJoinErr String))

;: Registry fields of one typed task: native handle, clear-TID cell, raw result
;: cell, task kind, typed result cell (0 for scalar kinds), and the raw handle
;: of the spanning atomic arena that owns the typed result (0 if none).
(define task-field-count : i64
  6)

;: Registry field holding a task's kind.
(define task-kind-field : i64
  3)

;: Task kind of a generated `(handle i64)` task.
(define task-kind-i64 : i64
  1)

;: Task kind of a generated `(handle bool)` task.
(define task-kind-bool : i64
  2)

;: Task kind of a generated `(handle (type unit))` task.
(define task-kind-unit : i64
  3)

;: Task kind of a `spawn-string` task.
(define task-kind-string : i64
  4)

;: Task kind of a `spawn-i64-vec` task.
(define task-kind-i64-vec : i64
  5)

;: Task kind of a `spawn-box-i64` task.
(define task-kind-box-i64 : i64
  6)

;: Typed handle returned by `spawn-string`. Like every typed task handle it
;: carries only the task's registry token; see `task-join`.
(defstruct ThreadString
  (token i64 (:opaque))
  ;; A static empty String makes the handle structurally move-only.
  (ownership-marker String (:opaque)))

;: Typed handle returned by `spawn-i64-vec`; see `ThreadString`.
(defstruct ThreadI64Vec
  (token i64 (:opaque))
  (ownership-marker String (:opaque)))

;: Typed handle returned by `spawn-box-i64`; see `ThreadString`.
(defstruct ThreadBoxI64
  (token i64 (:opaque))
  (ownership-marker String (:opaque)))

;: Result returned by `spawn-string`.
(defenum ThreadStringSpawnResult
  (:must-use)
  (ThreadStringSpawnOk ThreadString)
  (ThreadStringSpawnErr String))

;: Result returned by `spawn-i64-vec`.
(defenum ThreadI64VecSpawnResult
  (:must-use)
  (ThreadI64VecSpawnOk ThreadI64Vec)
  (ThreadI64VecSpawnErr String))

;: Result returned by `spawn-box-i64`.
(defenum ThreadBoxI64SpawnResult
  (:must-use)
  (ThreadBoxI64SpawnOk ThreadBoxI64)
  (ThreadBoxI64SpawnErr String))

;: Result returned by `join-string`.
(defenum ThreadStringJoinResult
  (:must-use)
  (ThreadStringJoinOk String)
  (ThreadStringJoinErr String))

;: Result returned by `join-i64-vec`.
(defenum ThreadI64VecJoinResult
  (:must-use)
  (ThreadI64VecJoinOk thread-i64-vec.Vec)
  (ThreadI64VecJoinErr String))

;: Result returned by `join-box-i64`.
(defenum ThreadBoxI64JoinResult
  (:must-use)
  (ThreadBoxI64JoinOk (Box i64))
  (ThreadBoxI64JoinErr String))

;: Opaque counting semaphore handle.
(defstruct ThreadSemaphore
  (handle i64))

;: Result returned by `semaphore-create`.
(defenum ThreadSemaphoreResult
  (:must-use)
  (ThreadSemaphoreOk ThreadSemaphore)
  (ThreadSemaphoreErr String))

;: Return true when raw thread spawn succeeded.
(define (spawn-result-ok? [result : (& result ThreadSpawnResult)]) : bool
  (match result
    [(ThreadSpawnOk _) true]
    [(ThreadSpawnErr _) false]))

;: Return the raw spawned thread handle, or `fallback` when spawn failed.
(unsafe
  (define (spawn-result-handle-or
    [result : (& result ThreadSpawnResult)]
    [fallback : i64]) : i64
    (match result
      [(ThreadSpawnOk thread) thread.handle]
      [(ThreadSpawnErr _) fallback])))

;: Return the raw spawned thread clear-tid address, or `fallback`.
(unsafe
  (define (spawn-result-clear-tid-addr-or
    [result : (& result ThreadSpawnResult)]
    [fallback : i64]) : i64
    (match result
      [(ThreadSpawnOk thread) thread.clear-tid-addr]
      [(ThreadSpawnErr _) fallback])))

;: Return the raw spawned thread result address, or `fallback`.
(unsafe
  (define (spawn-result-result-addr-or
    [result : (& result ThreadSpawnResult)]
    [fallback : i64]) : i64
    (match result
      [(ThreadSpawnOk thread) thread.result-addr]
      [(ThreadSpawnErr _) fallback])))

;: Return the raw spawned thread, or `fallback` when spawn failed.
(unsafe
  (define (spawn-result-thread-or
    [result : ThreadSpawnResult]
    [fallback : Thread]) : Thread
    (match result
      [(ThreadSpawnOk thread) thread]
      [(ThreadSpawnErr _) fallback])))

;: Return the raw join code, or `fallback` when join failed.
(define (join-result-value-or [result : ThreadJoinResult] [fallback : i64]) : i64
  (match result
    [(ThreadJoinOk value) value]
    [(ThreadJoinErr _) fallback]))

;: Backend-owned Windows entry pointer passed only to unsafe CreateThread.
;: Its explicit unsafe C pointer type permits passage to CreateThread while
;: preserving the unsafe-call effect through aliases and stored values (#7742).
(cfg
  windows
  (extern thread-windows-entry (:symbol "tl_thread_entry_ptr") : (CFunc
    unsafe-non-null
    (-> i64 i64))))

;: Linux runtime hook that installs this thread's default arena TLS slot.
(cfg
  linux
  (extern (thread-linux-runtime-init) : unit (:symbol "tl_thread_init")))

;: Linux register-only clone(2) trampoline; starts `child-closure` on `child-stack`
;: with `%rbp = 0` and `control` as its sole argument, never sharing the parent frame.
(cfg
  linux
  (unsafe
    (extern (thread-linux-clone
      [flags : i64]
      [child-stack : i64]
      [control : i64]
      [child-closure : i64]) : i64 (:symbol "tl_linux_clone"))))

;: Install the raw-clone worker's stack bounds for allocation-free debug-build
;: fatal backtraces. The declaration and call disappear outside backtrace
;: builds, so ordinary thread startup remains byte-for-byte unchanged.
(cfg
  (all linux compiler-backtrace)
  (unsafe
    (extern (thread-linux-backtrace-stack-set [low : i64] [high : i64]) : unit (:symbol "tl_backtrace_stack_set"))))

;: Windows kernel32 `CreateThread`.
(cfg
  windows
  (unsafe
    (extern (thread-windows-create-thread
      [security : i64]
      [stack-size : i64]
      [entry : (CFunc unsafe-non-null (-> i64 i64))]
      [context : i64]
      [flags : i32]
      [thread-id : i64]) : i64 (:symbol "CreateThread"))))

;: Windows kernel32 `WaitForSingleObject`.
(cfg
  windows
  (unsafe
    (extern (thread-windows-wait-single [handle : i64] [ms : u32]) : u32 (:symbol "WaitForSingleObject"))))

;: Windows kernel32 `CloseHandle`.
(cfg
  windows
  (unsafe
    (extern (thread-windows-close-handle [handle : i64]) : i32 (:symbol "CloseHandle"))))

;: Windows kernel32 `SwitchToThread`.
(cfg
  windows
  (extern (thread-windows-switch-to-thread) : i32 (:symbol "SwitchToThread")))

;: Windows kernel32 `GetActiveProcessorCount`.
(cfg
  windows
  (extern (thread-windows-active-processor-count [group : u16]) : u32 (:symbol "GetActiveProcessorCount")))

;: Windows kernel32 `CreateSemaphoreA`.
(cfg
  windows
  (unsafe
    (extern (thread-windows-create-semaphore
      [security : i64]
      [initial : i32]
      [maximum : i32]
      [name : i64]) : i64 (:symbol "CreateSemaphoreA"))))

;: Windows kernel32 `ReleaseSemaphore`.
(cfg
  windows
  (unsafe
    (extern (thread-windows-release-semaphore
      [handle : i64]
      [release-count : i32]
      [previous-count : i64]) : i32 (:symbol "ReleaseSemaphore"))))

;: Default stack bytes reserved for Linux raw-clone workers.
(define default-stack-size : i64
  1048576)

;: Maximum semaphore count used by the Windows wrapper.
(define semaphore-max-count : i32
  (cast 2147483647 : i32))

;: Windows wait status and timeout constants.
(define windows-wait-object-0 : u32
  (cast 0 : u32))

;: Windows status returned when a finite wait reaches its deadline.
(define windows-wait-timeout : u32
  (cast 258 : u32))

;: Windows sentinel used only by the consuming blocking operations.
(define windows-wait-infinite : u32
  (cast 4294967295 : u32))

;: Largest finite timeout accepted by one Windows wait call.
(define windows-wait-max-finite-ms : i64
  4294967294)

;: Return the integer address of a private dynamic u8 backing buffer.
(unsafe
  (define (array-u8-addr [buf : (& buf (__tl_dyn-array u8))]) : i64
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data (deref buf)) : (Ptr u8)))
        : i64))))

;: Return the integer address of a private dynamic u64 backing buffer.
(unsafe
  (define (array-u64-addr [buf : (& buf (__tl_dyn-array u64))]) : i64
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data (deref buf)) : (Ptr u8)))
        : i64))))

;: Return the integer address of a private dynamic i64 backing buffer.
(unsafe
  (define (array-i64-addr [buf : (& buf (__tl_dyn-array i64))]) : i64
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data (deref buf)) : (Ptr u8)))
        : i64))))

;: Return the integer address of a private dynamic String backing buffer.
(unsafe
  (define (array-string-addr [buf : (& buf (__tl_dyn-array String))]) : i64
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data (deref buf)) : (Ptr u8)))
        : i64))))

;: Return the integer address of a private i64 Vec result cell.
(unsafe
  (define (array-i64-vec-addr
    [buf : (& buf (__tl_dyn-array thread-i64-vec.Vec))]) : i64
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data (deref buf)) : (Ptr u8)))
        : i64))))

;: Convert an integer address into a mutable i32 pointer.
(unsafe
  (define (addr->mut-i32 [addr : i64]) : (MutPtr i32)
    (unsafe
      (int->ptr (cast addr : u64) : (MutPtr i32)))))

;: Convert an integer address into a mutable i64 pointer.
(unsafe
  (define (addr->mut-i64 [addr : i64]) : (MutPtr i64)
    (unsafe
      (int->ptr (cast addr : u64) : (MutPtr i64)))))

;: Convert an integer address into a mutable `String` pointer.
(unsafe
  (define (addr->mut-string [addr : i64]) : (MutPtr String)
    (unsafe
      (int->ptr (cast addr : u64) : (MutPtr String)))))

;: Convert an integer address into a mutable i64 Vec pointer.
(unsafe
  (define (addr->mut-i64-vec [addr : i64]) : (MutPtr thread-i64-vec.Vec)
    (unsafe
      (int->ptr (cast addr : u64) : (MutPtr thread-i64-vec.Vec)))))

;: Read an i32 from `addr`.
(unsafe
  (define (read-i32 [addr : i64]) : i32
    (unsafe
      (ptr-read
        (ptr-cast
          (unsafe
            (addr->mut-i32 addr))
          : (Ptr i32))))))

;: Write an i32 to `addr`.
(unsafe
  (define (write-i32! [addr : i64] [value : i32]) : unit
    (unsafe
      (ptr-write!
        (unsafe
          (addr->mut-i32 addr))
        value))))

;: Read an i64 from `addr`.
(unsafe
  (define (read-i64 [addr : i64]) : i64
    (unsafe
      (ptr-read
        (ptr-cast
          (unsafe
            (addr->mut-i64 addr))
          : (Ptr i64))))))

;: Write an i64 to `addr`.
(unsafe
  (define (write-i64! [addr : i64] [value : i64]) : unit
    (unsafe
      (ptr-write!
        (unsafe
          (addr->mut-i64 addr))
        value))))

;: Read a `String` from `addr`.
(unsafe
  (define (read-string [addr : i64]) : String
    (unsafe
      (ptr-read
        (ptr-cast
          (unsafe
            (addr->mut-string addr))
          : (Ptr String))))))

;: Write a `String` to `addr`.
(unsafe
  (define (write-string! [addr : i64] [value : String]) : unit
    (unsafe
      (ptr-write!
        (unsafe
          (addr->mut-string addr))
        value))))

;: Read an owned i64 Vec from `addr`.
(unsafe
  (define (read-i64-vec [addr : i64]) : thread-i64-vec.Vec
    (unsafe
      (ptr-read
        (ptr-cast
          (unsafe
            (addr->mut-i64-vec addr))
          : (Ptr thread-i64-vec.Vec))))))

;: Write an owned i64 Vec to `addr`.
(unsafe
  (define (write-i64-vec! [addr : i64] [value : thread-i64-vec.Vec]) : unit
    (unsafe
      (ptr-write!
        (unsafe
          (addr->mut-i64-vec addr))
        value))))

;: Consume an i64 Vec and copy its live prefix into fresh active-arena storage.
(define (i64-vec-copy [src : thread-i64-vec.Vec]) : thread-i64-vec.Vec
  (let
    [n : i64 (thread-i64-vec.len (& src))]
    [out : thread-i64-vec.Vec (thread-i64-vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (thread-i64-vec.push-ref! (&mut out) (thread-i64-vec.get (& src) i 0))
      (set! i (+ i 1)))
    out))

;: Linux raw clone flags for same-process worker threads.
(define (linux-clone-flags) : i64
  2428672)

;: Linux futex wait operation.
(unsafe
  (define (linux-futex-wait [addr : i64] [expected : i64]) : i64
    (unsafe
      (syscall 202 addr 0 expected 0 0 0))))

;: Linux futex wait with a bounded relative timespec.
(unsafe
  (define (linux-futex-wait-for
    [addr : i64]
    [expected : i64]
    [timeout-addr : i64]) : i64
    (unsafe
      (syscall 202 addr 0 expected timeout-addr 0 0))))

;: Read Linux CLOCK_MONOTONIC into caller-owned reusable timespec storage.
;: The caller must supply at least two live i64 slots for the kernel write.
(unsafe
  (define (linux-monotonic-ms [timespec : (&mut timespec (__tl_dyn-array i64))]) : i64
    (let
      [status : i64
        (unsafe
          (syscall
            228
            1
            (unsafe
              (array-i64-addr timespec))))]
      (if (< status 0)
        -1
        (+ (* (array-ref timespec 0) 1000) (/ (array-ref timespec 1) 1000000))))))

;: Linux futex wake operation.
(unsafe
  (define (linux-futex-wake [addr : i64]) : i64
    (unsafe
      (syscall 202 addr 1 2147483647 0 0 0))))

;: Linux current-thread exit syscall wrapper.
(define (linux-exit-current [code : i64]) : never
  (unsafe
    (syscall 60 code))
  (linux-exit-current code))

;: Linux child path entered via `linux-child-entry` on the child's fresh stack.
(unsafe
  (define (linux-child-main
    [entry : (-> i64 i64)]
    [arg : i64]
    [result-addr : i64]
    [started-addr : i64]
    ;; lint-allow: unused-variable -- consumed only in compiler-backtrace builds.
    [stack-low : i64]
    ;; lint-allow: unused-variable -- consumed only in compiler-backtrace builds.
    [stack-high : i64]) : never
    (begin
      (cfg linux (thread-linux-runtime-init) unit)
      (cfg
        (all linux compiler-backtrace)
        (unsafe
          (thread-linux-backtrace-stack-set stack-low stack-high))
        unit)
      (unsafe
        (write-i32! started-addr (cast 1 : i32)))
      (unsafe
        (linux-futex-wake started-addr))
      (let
        [result : i64 (entry arg)]
        (unsafe
          (write-i64! result-addr result))
        (linux-exit-current result)))))

;: Linux child entry invoked on the child's fresh stack with `%rbp = 0` by
;: `tl_linux_clone`. Reads start parameters from `control+32..+56` and enters
;: `linux-child-main`.
(cfg
  linux
  (unsafe
    (define (linux-child-entry [control : i64]) : i64
      (let
        [entry : (-> i64 i64)
          (unsafe
            (ptr-read
              (int->ptr (cast (+ control 32) : u64) : (Ptr (-> i64 i64)))))]
        [arg : i64
          (unsafe
            (read-i64 (+ control 40)))]
        [low : i64
          (unsafe
            (read-i64 (+ control 48)))]
        [top : i64
          (unsafe
            (read-i64 (+ control 56)))]
        (unsafe
          (linux-child-main entry arg (+ control 8) (+ control 4) low top))))))

;: Wait until the i32 at `addr` no longer equals `expected`.
(unsafe
  (define (linux-wait-i32-change [addr : i64] [expected : i32]) : unit
    (while (=
      (unsafe
        (read-i32 addr))
      expected)
      (begin
        (unsafe
          (linux-futex-wait addr (cast expected : i64)))
        unit))))

;: Linux implementation of `spawn`.
;: The private control page survives parent arena reset. Its first words are:
;: +0 clear-tid:i32, +4 started:i32, +8 result:i64, +16 stack-base:i64,
;: +24 stack-length:i64, +32 entry:(-> i64 i64), +40 arg:i64, +48 stack-low:i64,
;: +56 stack-high:i64. Only consuming join can release the stack and then this page.
(unsafe
  (define (linux-stack-unmap [base : i64] [length : i64]) : i64
    (unsafe
      (syscall 11 base length))))

(unsafe
  (define (linux-spawn-protected
    [entry : (-> i64 i64)]
    [arg : i64]
    [control : i64]
    [stack : i64]) : ThreadSpawnResult
    (let
      [length : i64 (+ default-stack-size 65536)]
      [low : i64 (+ stack 65536)]
      [top : i64 (+ low default-stack-size)]
      [protected : i64
        (unsafe
          (syscall 10 low default-stack-size 3))]
      (if (< protected 0)
        (begin
          (unsafe
            (linux-stack-unmap stack length))
          (unsafe
            (linux-stack-unmap control 4096))
          (ThreadSpawnErr "thread: stack protection failed"))
        (begin
          (unsafe
            (write-i32! control (cast 1 : i32)))
          (unsafe
            (write-i64! (+ control 16) stack))
          (unsafe
            (write-i64! (+ control 24) length))
          (unsafe
            (write-i64! (+ control 32) (cast entry : i64)))
          (unsafe
            (write-i64! (+ control 40) arg))
          (unsafe
            (write-i64! (+ control 48) low))
          (unsafe
            (write-i64! (+ control 56) top))
          (let
            [tid : i64
              (cfg
                linux
                (unsafe
                  (thread-linux-clone
                    (linux-clone-flags)
                    top
                    control
                    (cast
                      (lambda ([ctrl : i64]) : i64
                        (unsafe
                          (linux-child-entry ctrl)))
                      : i64)))
                -1)]
            (if (< tid 0)
              (begin
                (unsafe
                  (linux-stack-unmap stack length))
                (unsafe
                  (linux-stack-unmap control 4096))
                (ThreadSpawnErr "thread: spawn failed"))
              (begin
                (unsafe
                  (linux-wait-i32-change (+ control 4) (cast 0 : i32)))
                (ThreadSpawnOk (Thread tid control (+ control 8) ""))))))))))

;: Reserve the stack and control storage independently of user arenas. Keeping
;: the lower 64 KiB mapped PROT_NONE prevents a heap mapping filling the guard.
(unsafe
  (define (linux-spawn [entry : (-> i64 i64)] [arg : i64]) : ThreadSpawnResult
    (let
      [control : i64
        (unsafe
          (syscall 9 0 4096 3 0x22 -1 0))]
      (if (< control 0)
        (ThreadSpawnErr "thread: control reservation failed")
        (let
          [stack : i64
            (unsafe
              (syscall 9 0 (+ default-stack-size 65536) 0 0x22 -1 0))]
          (if (< stack 0)
            (begin
              (unsafe
                (linux-stack-unmap control 4096))
              (ThreadSpawnErr "thread: stack reservation failed"))
            (unsafe
              (linux-spawn-protected entry arg control stack))))))))

;: Windows spin-wait until the backend trampoline copies its start context.
(cfg
  windows
  (unsafe
    (define (thread-windows-wait-started [started-addr : i64]) : unit
      (while (=
        (unsafe
          (read-i32 started-addr))
        (cast 0 : i32))
        (begin
          (thread-windows-switch-to-thread)
          unit)))))

;: Start the backend trampoline with caller-owned result storage. The result
;: cell must remain live until the trampoline stores the entry's result.
;: On failure, the caller can read GetLastError immediately.
(cfg
  windows
  (unsafe
    (define (thread-windows-start-native
      [entry : (-> i64 i64)]
      [arg : i64]
      [result-addr : i64]) : i64
      (unsafe
        (let
          [started : i32 0]
          [started-addr : i64 (cast (ptr->int (ptr-addr-of started)) : i64)]
          [context : (Array u64 4)
            (array
              (cast entry : u64)
              (cast arg : u64)
              (cast result-addr : u64)
              (cast started-addr : u64))]
          [handle : i64
            (thread-windows-create-thread
              0
              0
              thread-windows-entry
              (cast (ptr->int (__tl_array-data context)) : i64)
              (cast 0 : i32)
              0)]
          (when (!= handle 0) (thread-windows-wait-started started-addr))
          handle)))))

;: Windows implementation of `spawn`.
(cfg
  windows
  (unsafe
    (define (thread-windows-spawn [entry : (-> i64 i64)] [arg : i64]) : ThreadSpawnResult
      (unsafe
        (let
          [result-cell : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          [result-addr : i64 (array-i64-addr result-cell)]
          [handle : i64 (thread-windows-start-native entry arg result-addr)]
          (if (= handle 0)
            (ThreadSpawnErr "thread: spawn failed")
            (ThreadSpawnOk (Thread handle 0 result-addr ""))))))))

;: Spawn `entry`, passing `arg`; the result can be joined exactly once.
(unsafe
  (define (spawn [entry : (-> i64 i64)] [arg : i64]) : ThreadSpawnResult
    (cfg
      windows
      (unsafe
        (thread-windows-spawn entry arg))
      (unsafe
        (linux-spawn entry arg)))))

;: Spawn `entry` and register it as a typed task of `kind` whose typed result,
;: if any, the worker publishes to `cell` in arena `owner`. The registry row is
;: reserved before the native thread starts, so a full registry fails with
;: "thread: task registry full" before any task code runs. No token validates
;: the reserved row until the native thread, its control state and `cell` are
;: complete and published; a failed native spawn frees the row.
(unsafe
  (define (task-spawn
    [entry : (-> i64 i64)]
    [kind : i64]
    [cell : i64]
    [owner : i64]) : ThreadTaskSpawnResult
    (let
      [token : i64
        (unsafe
          (registry.concurrency-reserve-resource
            registry.concurrency-family-thread
            task-field-count))]
      (if (<= token 0)
        (ThreadTaskSpawnErr "thread: task registry full")
        (match (unsafe
          (spawn entry 0))
          [(ThreadSpawnErr message)
            (unsafe
              (registry.concurrency-unreserve-resource
                token
                registry.concurrency-family-thread
                task-field-count))
            (ThreadTaskSpawnErr message)]
          [(ThreadSpawnOk raw)
            (unsafe
              (registry.concurrency-publish-resource
                token
                registry.concurrency-family-thread
                task-field-count
                raw.handle
                raw.clear-tid-addr
                raw.result-addr
                kind
                cell
                owner
                0))
            (ThreadTaskSpawnOk token)])))))

;: Private bridge used by generated `(handle i64)` modules.
;: The nullary task is compiler-checked and the integer context is fixed at 0.
(unsafe
  (define (handle-spawn-i64 [task : (-> i64)]) : ThreadTaskSpawnResult
    (unsafe
      (task-spawn
        (lambda ([_ignored : i64]) : i64
          (task))
        task-kind-i64
        0
        0))))

;: Private bridge used by generated `(handle bool)` modules.
;: The nullary task is compiler-checked and the integer context is fixed at 0.
(unsafe
  (define (handle-spawn-bool [task : (-> bool)]) : ThreadTaskSpawnResult
    (unsafe
      (task-spawn
        (lambda ([_ignored : i64]) : i64
          (if (task)
            1
            0))
        task-kind-bool
        0
        0))))

;: Private bridge used by generated `(handle (type unit))` modules.
;: The nullary task is compiler-checked and the integer context is fixed at 0.
(unsafe
  (define (handle-spawn-unit [task : (-> unit)]) : ThreadTaskSpawnResult
    (unsafe
      (task-spawn
        (lambda ([_ignored : i64]) : i64
          (task)
          0)
        task-kind-unit
        0
        0))))

;: Spawn a compiler-checked direct nullary closure returning `String`.
;: The task runs with a fresh atomic arena as the active allocation target, then
;: copies its result into that arena before publishing it to the joiner. The
;: joined `String` therefore owns storage in an arena that can outlive both the
;: worker and the joining thread. The handle must be joined exactly once.
(define (spawn-string [task : (-> String)]) : ThreadStringSpawnResult
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [result : (__tl_dyn-array String)
      (in-arena owner (__tl_make-array String 1))]
    [result-addr : i64
      (unsafe
        (array-string-addr result))]
    (match (unsafe
      (task-spawn
        (lambda ([_ignored : i64]) : i64
          (let
            [value : String (in-arena owner (task))]
            [copied : String (in-arena owner (string.copy (& value)))]
            (unsafe
              (write-string! result-addr copied))
            0))
        task-kind-string
        result-addr
        (arena.raw-handle owner)))
      [(ThreadTaskSpawnOk token) (ThreadStringSpawnOk (ThreadString token ""))]
      [(ThreadTaskSpawnErr message) (ThreadStringSpawnErr message)])))

;: Spawn a compiler-checked direct nullary closure returning an owned i64 Vec.
;:
;: The task runs with a fresh atomic arena as the active allocation target, then
;: copies the Vec's live prefix once into that arena before publishing it to the
;: joiner. The explicit copy prevents a task from laundering storage returned
;: from a non-spanning owner. The handle must be joined exactly once.
(define (spawn-i64-vec [task : (-> thread-i64-vec.Vec)]) : ThreadI64VecSpawnResult
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [result : (__tl_dyn-array thread-i64-vec.Vec)
      (in-arena owner (__tl_make-array thread-i64-vec.Vec 1))]
    [result-addr : i64
      (unsafe
        (array-i64-vec-addr result))]
    (match (unsafe
      (task-spawn
        (lambda ([_ignored : i64]) : i64
          (let
            [value : thread-i64-vec.Vec (in-arena owner (task))]
            [copied : thread-i64-vec.Vec (in-arena owner (i64-vec-copy value))]
            (unsafe
              (write-i64-vec! result-addr copied))
            0))
        task-kind-i64-vec
        result-addr
        (arena.raw-handle owner)))
      [(ThreadTaskSpawnOk token) (ThreadI64VecSpawnOk (ThreadI64Vec token ""))]
      [(ThreadTaskSpawnErr message) (ThreadI64VecSpawnErr message)])))

;: Spawn a compiler-checked direct nullary closure returning `(Box i64)`.
;:
;: The task runs with a fresh atomic arena as the active allocation target, then
;: copies the boxed scalar payload to an atomic result cell. Join reconstructs a
;: fresh box in that same spanning owner. The handle must be joined exactly once.
(define (spawn-box-i64 [task : (-> (Box i64))]) : ThreadBoxI64SpawnResult
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [result : (__tl_dyn-array i64) (in-arena owner (__tl_make-array i64 1))]
    [result-addr : i64
      (unsafe
        (array-i64-addr result))]
    (match (unsafe
      (task-spawn
        (lambda ([_ignored : i64]) : i64
          (let
            [value : (Box i64) (in-arena owner (task))]
            (unsafe
              (write-i64! result-addr (__tl-box-place value)))
            0))
        task-kind-box-i64
        result-addr
        (arena.raw-handle owner)))
      [(ThreadTaskSpawnOk token) (ThreadBoxI64SpawnOk (ThreadBoxI64 token ""))]
      [(ThreadTaskSpawnErr message) (ThreadBoxI64SpawnErr message)])))

;: True when a Linux futex result should be followed by another state/deadline check.
(define (linux-wait-retry? [status : i64]) : bool
  (or (= status 0) (= status -4) (= status -11) (= status -110)))

;: Linux non-consuming bounded wait over the kernel-owned clear-TID cell.
(unsafe
  (define (linux-wait-for [thread : (& thread Thread)] [timeout-ms : i64]) : ThreadWaitResult
    (let
      [clear-addr : i64 thread.clear-tid-addr]
      (if (=
        (unsafe
          (read-i32 clear-addr))
        (cast 0 : i32))
        (ThreadWaitReady)
        (if (= timeout-ms 0)
          (ThreadWaitTimedOut)
          (let
            [clock : (__tl_dyn-array i64) (__tl_make-array i64 2)]
            [timeout : (__tl_dyn-array i64) (__tl_make-array i64 2)]
            [start-ms : i64
              (unsafe
                (linux-monotonic-ms (&mut clock)))]
            (if (< start-ms 0)
              (ThreadWaitErr "thread: wait monotonic clock unavailable")
              (let
                [done : bool false]
                [result : ThreadWaitResult (ThreadWaitTimedOut)]
                (while (not done)
                  (if (=
                    (unsafe
                      (read-i32 clear-addr))
                    (cast 0 : i32))
                    (begin
                      (set! result (ThreadWaitReady))
                      (set! done true))
                    (let
                      [now-ms : i64
                        (unsafe
                          (linux-monotonic-ms (&mut clock)))]
                      (if (< now-ms start-ms)
                        (begin
                          (set!
                            result
                            (ThreadWaitErr
                              "thread: wait monotonic clock unavailable"))
                          (set! done true))
                        (let
                          [elapsed-ms : i64 (- now-ms start-ms)]
                          (if (>= elapsed-ms timeout-ms)
                            (begin
                              (if (=
                                (unsafe
                                  (read-i32 clear-addr))
                                (cast 0 : i32))
                                (set! result (ThreadWaitReady))
                                (set! result (ThreadWaitTimedOut)))
                              (set! done true))
                            (let
                              [remaining-ms : i64 (- timeout-ms elapsed-ms)]
                              (time.timespec-from-ms!
                                (&mut timeout)
                                remaining-ms)
                              (let
                                [status : i64
                                  (unsafe
                                    (linux-futex-wait-for
                                      clear-addr
                                      1
                                      (unsafe
                                        (array-i64-addr (& timeout)))))]
                                (unless
                                  (linux-wait-retry? status)
                                  (set!
                                    result
                                    (ThreadWaitErr "thread: wait failed"))
                                  (set! done true))))))))))
                result))))))))

;: Windows non-consuming bounded wait, split to avoid the `INFINITE` sentinel.
(cfg
  windows
  (unsafe
    (define (thread-windows-wait-for
      [thread : (& thread Thread)]
      [timeout-ms : i64]) : ThreadWaitResult
      (let
        [remaining-ms : i64 timeout-ms]
        [done : bool false]
        [result : ThreadWaitResult (ThreadWaitTimedOut)]
        (while (not done)
          (let
            [chunk-ms : i64
              (if (> remaining-ms windows-wait-max-finite-ms)
                windows-wait-max-finite-ms
                remaining-ms)]
            [waited : u32
              (unsafe
                (thread-windows-wait-single thread.handle (cast chunk-ms : u32)))]
            (cond
              [(= waited windows-wait-object-0)
                (set! result (ThreadWaitReady))
                (set! done true)]
              [(= waited windows-wait-timeout)
                (if (<= remaining-ms chunk-ms)
                  (begin
                    (set! result (ThreadWaitTimedOut))
                    (set! done true))
                  (set! remaining-ms (- remaining-ms chunk-ms)))]
              [else
                (set! result (ThreadWaitErr "thread: wait failed"))
                (set! done true)])))
        result))))

;: Observe thread completion for at most `timeout-ms` without consuming the handle.
;:
;: A timeout of zero is a nonblocking poll. Ready, timeout, and wait failure all
;: leave the handle valid for another wait and for exactly one later `join`.
(unsafe
  (define (wait-for [thread : (& thread Thread)] [timeout-ms : i64]) : ThreadWaitResult
    (if (< timeout-ms 0)
      (ThreadWaitErr "thread: wait timeout must be nonnegative")
      (cfg
        windows
        (unsafe
          (thread-windows-wait-for thread timeout-ms))
        (unsafe
          (linux-wait-for thread timeout-ms))))))

;: Wait for a Linux raw-clone thread to clear its join cell.
(unsafe
  (define (linux-join [thread : Thread]) : ThreadJoinResult
    (let
      [clear-addr : i64 thread.clear-tid-addr]
      (while (not
        (=
          (unsafe
            (read-i32 clear-addr))
          (cast 0 : i32)))
        (begin
          (unsafe
            (linux-futex-wait clear-addr (cast 1 : i64)))
          unit))
      (let
        [result : i64
          (unsafe
            (read-i64 thread.result-addr))]
        [stack : i64
          (unsafe
            (read-i64 (+ clear-addr 16)))]
        [length : i64
          (unsafe
            (read-i64 (+ clear-addr 24)))]
        [released : i64
          (unsafe
            (linux-stack-unmap stack length))]
        (if (< released 0)
          (ThreadJoinErr "thread: stack release failed")
          (if (<
            (unsafe
              (linux-stack-unmap clear-addr 4096))
            0)
            (ThreadJoinErr "thread: control release failed")
            (ThreadJoinOk result)))))))

;: Windows implementation of `join`.
(cfg
  windows
  (unsafe
    (define (thread-windows-join [thread : Thread]) : ThreadJoinResult
      (let
        [waited : u32
          (unsafe
            (thread-windows-wait-single thread.handle windows-wait-infinite))]
        (if (not (= waited windows-wait-object-0))
          (ThreadJoinErr "thread: join failed")
          (begin
            (unsafe
              (thread-windows-close-handle thread.handle))
            (ThreadJoinOk
              (unsafe
                (read-i64 thread.result-addr)))))))))

;: Join a thread and return the entry function's i64 result.
(unsafe
  (define (join [thread : Thread]) : ThreadJoinResult
    (cfg
      windows
      (unsafe
        (thread-windows-join thread))
      (unsafe
        (linux-join thread)))))

;: The live registry row of typed task `token` with `kind`, or -1, checked by
;: table lookup while the caller holds the registry lock.
(unsafe
  (define (task-locked-row [token : i64] [kind : i64]) : i64
    (let
      [slot : i64
        (unsafe
          (registry.concurrency-locked-resource-token
            token
            registry.concurrency-family-thread
            task-field-count))]
      (if (and
        (>= slot 0)
        (=
          (unsafe
            (registry.concurrency-locked-field slot task-kind-field))
          kind))
        slot
        -1))))

;: Lease the registry row of typed task `token` with `kind`. The lease is not
;: ok, and no native state was touched, when the token is forged, stale,
;: already joined or of another kind.
(unsafe
  (define (task-acquire [token : i64] [kind : i64]) : registry.ConcurrencyLease
    (unsafe
      (registry.concurrency-lock!)
      (let
        [slot : i64 (task-locked-row token kind)]
        [lease : registry.ConcurrencyLease
          (if (< slot 0)
            (registry.ConcurrencyLease false -1 0 0 0 0 0 0 0 0 0 0 "")
            (registry.concurrency-locked-lease
              slot
              registry.concurrency-family-thread
              task-field-count))]
        (registry.concurrency-unlock!)
        lease))))

;: Observe typed task completion like `wait-for`, without consuming the task.
;: The task's registry row stays leased while its native state is observed, so
;: a concurrent join cannot release that state, and an invalid token fails
;: with "thread: invalid task handle" before any native handle or address is
;: used.
(unsafe
  (define (task-wait-for [token : i64] [kind : i64] [timeout-ms : i64]) : ThreadWaitResult
    (if (< timeout-ms 0)
      (ThreadWaitErr "thread: wait timeout must be nonnegative")
      (let
        [lease : registry.ConcurrencyLease
          (unsafe
            (task-acquire token kind))]
        (if (not lease.ok)
          (ThreadWaitErr "thread: invalid task handle")
          (let
            [raw : Thread (Thread lease.field0 lease.field1 lease.field2 "")]
            [result : ThreadWaitResult
              (unsafe
                (wait-for (& raw) timeout-ms))]
            (unsafe
              (registry.concurrency-release lease))
            result))))))

;: Give up the processor while a task close waits for leases to drain.
(unsafe
  (define (task-yield) : unit
    (cfg
      windows
      (begin
        (thread-windows-switch-to-thread)
        unit)
      (begin
        (unsafe
          (syscall 24))
        unit))))

;: Close the registry row of typed task `token` with `kind` exactly once. The
;: first closer marks the row closing under the lock, so every later wait or
;: join on any copy of the token fails before taking a lease; the closer then
;: only waits for the leases taken before the mark to drain. A wait holding
;: such a lease has a completed task to observe, so it releases promptly. The
;: claim is not ok when another join closed the row first or the token is
;: invalid.
(unsafe
  (define (task-close [token : i64] [kind : i64]) : registry.ConcurrencyClaim
    (unsafe
      (registry.concurrency-lock!))
    (let
      [slot : i64
        (unsafe
          (task-locked-row token kind))]
      (when
        (>= slot 0)
        (unsafe
          (registry.concurrency-locked-begin-close slot)))
      (unsafe
        (registry.concurrency-unlock!))
      (if (< slot 0)
        (registry.ConcurrencyClaim false 0 0 0 0 0 0 0 0 0 "")
        (let
          [drained : bool false]
          (while (not drained)
            (unsafe
              (registry.concurrency-lock!))
            (set!
              drained
              (=
                (unsafe
                  (registry.concurrency-locked-leases slot))
                0))
            (unsafe
              (registry.concurrency-unlock!))
            (unless
              drained
              (unsafe
                (task-yield))))
          (unsafe
            (registry.concurrency-lock!))
          (let
            [claim : registry.ConcurrencyClaim
              (unsafe
                (registry.concurrency-locked-detach
                  slot
                  registry.concurrency-family-thread
                  task-field-count))]
            (unsafe
              (registry.concurrency-unlock!))
            claim))))))

;: Join typed task `token` of `kind`, consuming its registration.
;:
;: Typed handles wrap this token in `(:opaque)` fields, while unsafe callers
;: can still pass raw tokens here; the registry decides what a token names.
;: The token is checked by table lookup (slot, generation, family, kind) under
;: the registry lock before any native handle, futex cell or result cell is
;: used, and those come only from the registry row. Join leases the row while
;: it waits for the task, then marks it closing under the lock and detaches it
;: once the leases taken before the mark have drained: exactly one join of a
;: task succeeds, and every other copy, and every stale, forged or other-kind
;: token, fails with "thread: invalid task handle". A copy waited on in a loop
;: cannot starve the join, because no lease starts after the mark.
(unsafe
  (define (task-join [token : i64] [kind : i64]) : ThreadTaskJoinResult
    (let
      [lease : registry.ConcurrencyLease
        (unsafe
          (task-acquire token kind))]
      (if (not lease.ok)
        (ThreadTaskJoinErr "thread: invalid task handle")
        (let
          [raw : Thread (Thread lease.field0 lease.field1 lease.field2 "")]
          [waited : ThreadWaitResult (ThreadWaitTimedOut)]
          (while (match waited
            [(ThreadWaitTimedOut) true]
            [_ false])
            (set!
              waited
              (unsafe
                (wait-for (& raw) 60000))))
          (unsafe
            (registry.concurrency-release lease))
          (match waited
            [(ThreadWaitErr message) (ThreadTaskJoinErr message)]
            [_
              (let
                [claim : registry.ConcurrencyClaim
                  (unsafe
                    (task-close token kind))]
                (if (not claim.ok)
                  (ThreadTaskJoinErr "thread: invalid task handle")
                  (match (unsafe
                    (join (Thread claim.field0 claim.field1 claim.field2 "")))
                    [(ThreadJoinOk result)
                      (ThreadTaskJoinOk result claim.field4 claim.field5)]
                    [(ThreadJoinErr message) (ThreadTaskJoinErr message)])))]))))))

;: Observe `spawn-string` task completion without consuming the handle.
(define (wait-for-string [thread : (& thread ThreadString)] [timeout-ms : i64]) : ThreadWaitResult
  (unsafe
    (task-wait-for thread.token task-kind-string timeout-ms)))

;: Observe `spawn-i64-vec` task completion without consuming the handle.
(define (wait-for-i64-vec [thread : (& thread ThreadI64Vec)] [timeout-ms : i64]) : ThreadWaitResult
  (unsafe
    (task-wait-for thread.token task-kind-i64-vec timeout-ms)))

;: Observe `spawn-box-i64` task completion without consuming the handle.
(define (wait-for-box-i64 [thread : (& thread ThreadBoxI64)] [timeout-ms : i64]) : ThreadWaitResult
  (unsafe
    (task-wait-for thread.token task-kind-box-i64 timeout-ms)))

;: Join a typed `String` thread and return its closure result.
(define (join-string [thread : ThreadString]) : ThreadStringJoinResult
  (match (unsafe
    (task-join thread.token task-kind-string))
    [(ThreadTaskJoinOk _ cell _)
      (ThreadStringJoinOk
        (unsafe
          (read-string cell)))]
    [(ThreadTaskJoinErr message) (ThreadStringJoinErr message)]))

;: Join a typed i64 Vec thread and return its owned closure result.
(define (join-i64-vec [thread : ThreadI64Vec]) : ThreadI64VecJoinResult
  (match (unsafe
    (task-join thread.token task-kind-i64-vec))
    [(ThreadTaskJoinOk _ cell _)
      (ThreadI64VecJoinOk
        (unsafe
          (read-i64-vec cell)))]
    [(ThreadTaskJoinErr message) (ThreadI64VecJoinErr message)]))

;: Join a typed `(Box i64)` thread and return its closure result, boxed in the
;: task's spanning atomic arena.
(define (join-box-i64 [thread : ThreadBoxI64]) : ThreadBoxI64JoinResult
  (match (unsafe
    (task-join thread.token task-kind-box-i64))
    [(ThreadTaskJoinOk _ cell owner)
      (ThreadBoxI64JoinOk
        (in-arena
          (unsafe
            (arena.from-raw-handle owner))
          (box
            (unsafe
              (read-i64 cell)))))]
    [(ThreadTaskJoinErr message) (ThreadBoxI64JoinErr message)]))

;: Count set bits in a positive byte value.
(define (count-byte-bits [byte : i64]) : i64
  (let
    [i : i64 0]
    [count : i64 0]
    (while (< i 8)
      (if (= (bit-and (shr byte i) 1) 1)
        (set! count (+ count 1))
        unit)
      (set! i (+ i 1)))
    count))

;: Count set CPU bits in a Linux affinity mask buffer.
(define (count-affinity-bytes [mask : (__tl_dyn-array u8)]) : i64
  (let
    [i : i64 0]
    [count : i64 0]
    (while (< i (array-length mask))
      (set! count (+ count (count-byte-bits (cast (array-ref mask i) : i64))))
      (set! i (+ i 1)))
    count))

;: Linux implementation of `default-worker-count`.
(define (linux-default-worker-count) : i64
  (let
    [mask : (__tl_dyn-array u8) (__tl_make-array u8 128)]
    [rc : i64
      (unsafe
        (syscall
          204
          0
          128
          (unsafe
            (array-u8-addr (& mask)))))]
    (if (< rc 0)
      1
      (let
        [count : i64 (count-affinity-bytes mask)]
        (if (< count 1)
          1
          count)))))

;: Windows implementation of `default-worker-count`.
(cfg
  windows
  (define (thread-windows-default-worker-count) : i64
    (let
      [count : i64
        (cast (thread-windows-active-processor-count (cast 0xffff : u16)) : i64)]
      (if (< count 1)
        1
        count))))

;: Return the host's default worker count, falling back to 1.
(define (default-worker-count) : i64
  (cfg
    windows
    (thread-windows-default-worker-count)
    (linux-default-worker-count)))

;: Create a counting semaphore and return its raw handle, or `fallback`.
(unsafe
  (define (semaphore-create-handle-or [initial : i64] [fallback : i64]) : i64
    (if (< initial 0)
      fallback
      (if (> initial (cast semaphore-max-count : i64))
        fallback
        (cfg
          windows
          (let
            [handle : i64
              (unsafe
                (thread-windows-create-semaphore
                  0
                  (cast initial : i32)
                  semaphore-max-count
                  0))]
            (if (= handle 0)
              fallback
              handle))
          (let
            [fd : i64
              (unsafe
                (syscall 290 initial 1))]
            (if (< fd 0)
              fallback
              fd)))))))

;: Create a counting semaphore.
(unsafe
  (define (semaphore-create [initial : i64]) : ThreadSemaphoreResult
    (if (< initial 0)
      (ThreadSemaphoreErr
        "thread: semaphore initial count must be non-negative")
      (if (> initial (cast semaphore-max-count : i64))
        (ThreadSemaphoreErr "thread: semaphore initial count exceeds maximum")
        (let
          [handle : i64
            (unsafe
              (semaphore-create-handle-or initial -1))]
          (if (= handle -1)
            (ThreadSemaphoreErr "thread: semaphore create failed")
            (ThreadSemaphoreOk (ThreadSemaphore handle))))))))

;: Wait for one semaphore token.
(unsafe
  (define (semaphore-wait [sem : ThreadSemaphore]) : bool
    (cfg
      windows
      (=
        (unsafe
          (thread-windows-wait-single sem.handle windows-wait-infinite))
        windows-wait-object-0)
      (let
        [buf : (__tl_dyn-array u64) (__tl_make-array u64 1)]
        [done : bool false]
        [ok : bool false]
        (while (not done)
          (let
            [n : i64
              (unsafe
                (syscall
                  0
                  sem.handle
                  (unsafe
                    (array-u64-addr (& buf)))
                  8))]
            (if (= n 8)
              (begin
                (set! ok true)
                (set! done true))
              (if (= n -4)
                unit
                (set! done true)))))
        ok))))

;: Post one semaphore token.
(unsafe
  (define (semaphore-post [sem : ThreadSemaphore]) : bool
    (cfg
      windows
      (not
        (=
          (unsafe
            (thread-windows-release-semaphore sem.handle (cast 1 : i32) 0))
          (cast 0 : i32)))
      (let
        [buf : (__tl_dyn-array u64) (__tl_make-array u64 1)]
        (set! (array-ref buf 0) (cast 1 : u64))
        (=
          (unsafe
            (syscall
              1
              sem.handle
              (unsafe
                (array-u64-addr (& buf)))
              8))
          8)))))

;: Close a semaphore handle.
(unsafe
  (define (semaphore-close [sem : ThreadSemaphore]) : bool
    (cfg
      windows
      (not
        (=
          (unsafe
            (thread-windows-close-handle sem.handle))
          (cast 0 : i32)))
      (=
        (unsafe
          (syscall 3 sem.handle))
        0))))

;: Inline test failure helper.
(define (test-fail) : unit
  (/ 1 0)
  unit)

;: Inline test boolean assertion.
(define (test-assert [ok : bool]) : unit
  (if ok
    unit
    (test-fail)))

;: Inline test integer assertion.
(define (test-assert-i64-eq [actual : i64] [expected : i64]) : unit
  (test-assert (= actual expected)))

;: Inline test assertion for semaphore validation failures.
(define (test-assert-semaphore-err [initial : i64]) : unit
  (test-assert
    (=
      (unsafe
        (semaphore-create-handle-or initial -1))
      -1)))

(test
  thread-api
  (let
    [mask : (__tl_dyn-array u8) (__tl_make-array u8 4)]
    (set! (array-ref mask 0) (cast 0 : u8))
    (set! (array-ref mask 1) (cast 1 : u8))
    (set! (array-ref mask 2) (cast 3 : u8))
    (set! (array-ref mask 3) (cast 255 : u8))
    (test-assert (>= (default-worker-count) 1))
    (test-assert-i64-eq (count-byte-bits 0) 0)
    (test-assert-i64-eq (count-byte-bits 1) 1)
    (test-assert-i64-eq (count-byte-bits 3) 2)
    (test-assert-i64-eq (count-byte-bits 255) 8)
    (test-assert-i64-eq (count-affinity-bytes mask) 11)
    (test-assert-semaphore-err -1)
    (test-assert-semaphore-err 2147483648)))