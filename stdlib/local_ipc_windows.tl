;# Windows x86-64 adapter for `stdlib.local_ipc`: the client end of one local
;# named pipe, reached through checked Kernel32 bindings.
;#
;# `adapter` returns the `LocalIpcAdapter` to hand to `local_ipc.connect`.
;# `local_ipc.connect` applies the peer policy to the server process and session
;# ids this adapter reports.
;#
;# Only the local `\\.\pipe\<name>` form exists here. Every connect attempt
;# re-checks the name with `local_ipc.windows-pipe-bytes-valid?` and converts
;# it to NUL-terminated UTF-16 without lossy replacement before any host call,
;# so a remote `\\server\pipe\...`, a device path, malformed UTF-8 or an
;# overlong name never reaches `CreateFileW`. The client opens the pipe with
;# read/write access, `OPEN_EXISTING` and `FILE_FLAG_OVERLAPPED`, at the
;# `SECURITY_IDENTIFICATION` impersonation level, so a server can identify the
;# client but not act as it. Access is decided by the security descriptor the
;# server created; possessing a pipe name does not authenticate its server, and
;# the reported process and session ids are untrusted policy inputs.
;#
;# `ERROR_PIPE_BUSY` reports `RetryConnect` after remembering the name; the
;# contract's pause then calls `WaitNamedPipeW` on it for one slice of
;# 1..`local_ipc.wait-slice-ms` milliseconds under the caller's deadline. Zero
;# (the server's default) and the infinite sentinel are never passed.
;#
;# A connected pipe lives in a process-wide table of `slot-capacity` slots with
;# its own manual-reset event and one OS allocation holding the `OVERLAPPED`
;# and a `local_ipc.transfer-max`-byte staging area. The contract sees only a
;# token encoding a slot and that slot's generation; every operation validates
;# the token and holds the slot exclusively across its host calls, so a stale
;# or forged token never reaches a handle, a concurrent caller gets `Busy`, and
;# every handle is closed exactly once.
;#
;# Reads and writes issue one overlapped operation on the staging area: a write
;# copies its bytes in first, and a read copies its completed bytes out into
;# the buffer of the call that observes completion. An operation still running
;# is reported `Pending`; `poll-pending` waits for the event for one bounded
;# slice and asks `GetOverlappedResult` without waiting. `cancel-pending` calls
;# `CancelIoEx` for that exact operation; it is not completion. A cancellation
;# that loses the race (`ERROR_NOT_FOUND`) changes nothing: the completion is
;# observed by the next poll, and positive progress always wins. A canceled
;# operation with no progress completes as `Canceled`. Close cancels a pending
;# operation, waits a bounded number of slices for its terminal completion,
;# closes the pipe and waits again; the event and the staging allocation are
;# released only once the completion was observed, and are otherwise kept
;# forever and the close reported corrupt. No operation outlives its storage.
;#
;# Pipes have no readiness: `wait-ready` validates its token and reports
;# `Ready` without a host call, and a primitive read with no data waiting
;# completes `Canceled`. Use the wait-capable helpers.
;#
;# On other targets every host call fails with `ERROR_CALL_NOT_IMPLEMENTED`,
;# which is `UnsupportedTarget`.
(import stdlib.byte_buf)
(import stdlib.local_ipc)
(import stdlib.string)
(import stdlib.time)

;: Host call numbers, the first argument of `host`.
(define call-create-file : i64
  1)

;: See `call-create-file`.
(define call-wait-named-pipe : i64
  2)

;: See `call-create-file`.
(define call-create-event : i64
  3)

;: See `call-create-file`.
(define call-read-file : i64
  4)

;: See `call-create-file`.
(define call-write-file : i64
  5)

;: See `call-create-file`.
(define call-overlapped-result : i64
  6)

;: See `call-create-file`.
(define call-cancel-io : i64
  7)

;: See `call-create-file`.
(define call-wait-object : i64
  8)

;: See `call-create-file`.
(define call-close-handle : i64
  9)

;: See `call-create-file`.
(define call-server-process-id : i64
  10)

;: See `call-create-file`.
(define call-server-session-id : i64
  11)

;: See `call-create-file`.
(define call-sleep : i64
  12)

;: See `call-create-file`.
(define call-virtual-alloc : i64
  13)

;: See `call-create-file`.
(define call-virtual-free : i64
  14)

;: Win32 error codes this adapter distinguishes.
(define error-file-not-found : i64
  2)

;: See `error-file-not-found`.
(define error-path-not-found : i64
  3)

;: See `error-file-not-found`.
(define error-too-many-open-files : i64
  4)

;: See `error-file-not-found`.
(define error-access-denied : i64
  5)

;: See `error-file-not-found`.
(define error-invalid-handle : i64
  6)

;: See `error-file-not-found`.
(define error-not-enough-memory : i64
  8)

;: See `error-file-not-found`.
(define error-outofmemory : i64
  14)

;: See `error-file-not-found`.
(define error-not-supported : i64
  50)

;: See `error-file-not-found`.
(define error-bad-netpath : i64
  53)

;: See `error-file-not-found`.
(define error-broken-pipe : i64
  109)

;: See `error-file-not-found`.
(define error-call-not-implemented : i64
  120)

;: See `error-file-not-found`.
(define error-sem-timeout : i64
  121)

;: See `error-file-not-found`.
(define error-invalid-name : i64
  123)

;: See `error-file-not-found`.
(define error-bad-pathname : i64
  161)

;: See `error-file-not-found`.
(define error-pipe-busy : i64
  231)

;: See `error-file-not-found`.
(define error-no-data : i64
  232)

;: See `error-file-not-found`.
(define error-pipe-not-connected : i64
  233)

;: See `error-file-not-found`.
(define error-more-data : i64
  234)

;: See `error-file-not-found`.
(define error-operation-aborted : i64
  995)

;: See `error-file-not-found`.
(define error-io-incomplete : i64
  996)

;: See `error-file-not-found`.
(define error-io-pending : i64
  997)

;: See `error-file-not-found`.
(define error-no-system-resources : i64
  1450)

;: `GENERIC_READ | GENERIC_WRITE`.
(define access-read-write : i64
  3221225472)

;: `OPEN_EXISTING`.
(define open-existing : i64
  3)

;: `FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION`.
(define open-flags : i64
  1074855936)

;: `INVALID_HANDLE_VALUE`.
(define invalid-handle-value : i64
  -1)

;: `WAIT_OBJECT_0`, `WAIT_TIMEOUT` and `WAIT_FAILED`.
(define wait-object-0 : i64
  0)

;: See `wait-object-0`.
(define wait-timeout : i64
  258)

;: See `wait-object-0`.
(define wait-failed : i64
  4294967295)

;: `STATUS_PENDING`, the `OVERLAPPED.Internal` value of a running operation.
(define status-pending : i64
  259)

;: `MEM_COMMIT | MEM_RESERVE`, `PAGE_READWRITE` and `MEM_RELEASE`.
(define mem-commit-reserve : i64
  12288)

;: See `mem-commit-reserve`.
(define page-read-write : i64
  4)

;: See `mem-commit-reserve`.
(define mem-release : i64
  32768)

;: x64 `OVERLAPPED`: 32 bytes, `Internal` at 0, `InternalHigh` at 8, the file
;: offset at 16 and `hEvent` at 24.
(define overlapped-size : i64
  32)

;: See `overlapped-size`.
(define overlapped-event-offset : i64
  24)

;: Offset of the staging area in a slot's allocation.
(define staging-offset : i64
  64)

;: Bytes of a slot's allocation: the `OVERLAPPED`, padding and the staging area.
(define block-size : i64
  (+ staging-offset local_ipc.transfer-max))

;: UTF-16 units of the converted-name storage: the longest accepted name plus
;: its NUL, rounded up. The last unit is never written.
(define wide-capacity : i64
  260)

;: Kernel32. Handles and pointers cross as i64.
(cfg
  windows
  (unsafe
    (extern (k32-create-file
      [name : i64]
      [access : u32]
      [share : u32]
      [security : i64]
      [disposition : u32]
      [flags : u32]
      [template : i64]) : i64 (:symbol "CreateFileW"))))

(cfg
  windows
  (unsafe
    (extern (k32-wait-named-pipe [name : i64] [ms : u32]) : i32 (:symbol "WaitNamedPipeW"))))

(cfg
  windows
  (unsafe
    (extern (k32-create-event
      [security : i64]
      [manual-reset : i32]
      [initial : i32]
      [name : i64]) : i64 (:symbol "CreateEventW"))))

(cfg
  windows
  (unsafe
    (extern (k32-read-file
      [handle : i64]
      [data : i64]
      [count : u32]
      [done : i64]
      [overlapped : i64]) : i32 (:symbol "ReadFile"))))

(cfg
  windows
  (unsafe
    (extern (k32-write-file
      [handle : i64]
      [data : i64]
      [count : u32]
      [done : i64]
      [overlapped : i64]) : i32 (:symbol "WriteFile"))))

(cfg
  windows
  (unsafe
    (extern (k32-overlapped-result
      [handle : i64]
      [overlapped : i64]
      [done : i64]
      [wait : i32]) : i32 (:symbol "GetOverlappedResult"))))

(cfg
  windows
  (unsafe
    (extern (k32-cancel-io [handle : i64] [overlapped : i64]) : i32 (:symbol "CancelIoEx"))))

(cfg
  windows
  (unsafe
    (extern (k32-wait-object [handle : i64] [ms : u32]) : u32 (:symbol "WaitForSingleObject"))))

(cfg
  windows
  (unsafe
    (extern (k32-close-handle [handle : i64]) : i32 (:symbol "CloseHandle"))))

(cfg
  windows
  (unsafe
    (extern (k32-server-process-id [handle : i64] [id : i64]) : i32 (:symbol "GetNamedPipeServerProcessId"))))

(cfg
  windows
  (unsafe
    (extern (k32-server-session-id [handle : i64] [id : i64]) : i32 (:symbol "GetNamedPipeServerSessionId"))))

(cfg
  windows
  (unsafe
    (extern (k32-sleep [ms : u32]) : unit (:symbol "Sleep"))))

(cfg
  windows
  (unsafe
    (extern (k32-virtual-alloc
      [address : i64]
      [size : i64]
      [kind : u32]
      [protect : u32]) : i64 (:symbol "VirtualAlloc"))))

(cfg
  windows
  (unsafe
    (extern (k32-virtual-free [address : i64] [size : i64] [kind : u32]) : i32 (:symbol "VirtualFree"))))

(cfg windows (extern (k32-last-error) : u32 (:symbol "GetLastError")))

;: One host call's return value and the `GetLastError` read right after it.
(defstruct WinHostResult
  (value i64)
  (error i64))

;: One Kernel32 call. Other targets report `ERROR_CALL_NOT_IMPLEMENTED`. Under
;: `typelisp test` it passes through the injection hooks at the end of this
;: module.
(unsafe
  (define (host
    [call : i64]
    [a : i64]
    [b : i64]
    [c : i64]
    [d : i64]
    [e : i64]
    [f : i64]
    [g : i64]) : WinHostResult
    (cfg
      test
      (unsafe
        (test-host call a b c d e f g))
      (unsafe
        (host-raw call a b c d e f g)))))

;: The value a failed call returns, as other targets report it.
(define (failure-value [call : i64]) : i64
  (cond
    [(= call call-create-file) invalid-handle-value]
    [(= call call-wait-object) wait-failed]
    [else 0]))

;: The host call itself.
(unsafe
  (define (host-raw
    [call : i64]
    ;; lint-allow: unused-variable -- Windows-only call argument
    [a : i64]
    ;; lint-allow: unused-variable -- Windows-only call argument
    [b : i64]
    ;; lint-allow: unused-variable -- Windows-only call argument
    [c : i64]
    ;; lint-allow: unused-variable -- Windows-only call argument
    [d : i64]
    ;; lint-allow: unused-variable -- Windows-only call argument
    [e : i64]
    ;; lint-allow: unused-variable -- Windows-only call argument
    [f : i64]
    ;; lint-allow: unused-variable -- Windows-only call argument
    [g : i64]) : WinHostResult
    (cfg
      windows
      (let
        [value : i64
          (cond
            [(= call call-create-file)
              (unsafe
                (k32-create-file
                  a
                  (cast b : u32)
                  (cast c : u32)
                  d
                  (cast e : u32)
                  (cast f : u32)
                  g))]
            [(= call call-wait-named-pipe)
              (cast
                (unsafe
                  (k32-wait-named-pipe a (cast b : u32)))
                : i64)]
            [(= call call-create-event)
              (unsafe
                (k32-create-event a (cast b : i32) (cast c : i32) d))]
            [(= call call-read-file)
              (cast
                (unsafe
                  (k32-read-file a b (cast c : u32) d e))
                : i64)]
            [(= call call-write-file)
              (cast
                (unsafe
                  (k32-write-file a b (cast c : u32) d e))
                : i64)]
            [(= call call-overlapped-result)
              (cast
                (unsafe
                  (k32-overlapped-result a b c (cast d : i32)))
                : i64)]
            [(= call call-cancel-io)
              (cast
                (unsafe
                  (k32-cancel-io a b))
                : i64)]
            [(= call call-wait-object)
              (cast
                (unsafe
                  (k32-wait-object a (cast b : u32)))
                : i64)]
            [(= call call-close-handle)
              (cast
                (unsafe
                  (k32-close-handle a))
                : i64)]
            [(= call call-server-process-id)
              (cast
                (unsafe
                  (k32-server-process-id a b))
                : i64)]
            [(= call call-server-session-id)
              (cast
                (unsafe
                  (k32-server-session-id a b))
                : i64)]
            [(= call call-sleep)
              (unsafe
                (k32-sleep (cast a : u32)))
              0]
            [(= call call-virtual-alloc)
              (unsafe
                (k32-virtual-alloc a b (cast c : u32) (cast d : u32)))]
            [(= call call-virtual-free)
              (cast
                (unsafe
                  (k32-virtual-free a b (cast c : u32)))
                : i64)]
            [else (failure-value call)])]
        [error : i64 (cast (k32-last-error) : i64)]
        (WinHostResult value error))
      (WinHostResult (failure-value call) error-call-not-implemented))))

;: A pointer as a host call argument.
(unsafe
  (define (ptr-arg [address : (MutPtr u8)]) : i64
    (unsafe
      (cast (ptr->int address) : i64))))

;: The byte at `offset` past `address`.
(unsafe
  (define (byte-at [address : i64] [offset : i64]) : (MutPtr u8)
    (unsafe
      (ptr-offset (int->ptr (cast address : u64) : (MutPtr u8)) offset))))

;: An adapter-corruption error.
(define (corrupt) : local_ipc.LocalIpcError
  (local_ipc.make-error (AdapterCorrupt) 0))

;: The error for Win32 `code` from `CreateFileW`, `CreateEventW`,
;: `VirtualAlloc` or `WaitNamedPipeW`.
(define (construction-error [code : i64]) : local_ipc.LocalIpcError
  (local_ipc.make-error
    (cond
      [(or
          (= code error-file-not-found)
          (= code error-path-not-found)
          (= code error-bad-netpath))
        (Unavailable)]
      [(= code error-access-denied) (PermissionDenied)]
      [(or
          (= code error-too-many-open-files)
          (= code error-not-enough-memory)
          (= code error-outofmemory)
          (= code error-no-system-resources))
        (ResourceExhausted)]
      [(or (= code error-invalid-name) (= code error-bad-pathname))
        (InvalidEndpoint)]
      [(or (= code error-not-supported) (= code error-call-not-implemented))
        (UnsupportedTarget)]
      [(= code 0) (AdapterCorrupt)]
      [else (HostFailure)])
    code))

;: The error for Win32 `code` from a data, peer or close call.
(define (connection-error [code : i64]) : local_ipc.LocalIpcError
  (local_ipc.make-error
    (cond
      [(or
          (= code error-broken-pipe)
          (= code error-no-data)
          (= code error-pipe-not-connected))
        (PeerClosed)]
      [(or
          (= code error-not-enough-memory)
          (= code error-outofmemory)
          (= code error-no-system-resources))
        (ResourceExhausted)]
      [(or (= code error-invalid-handle) (= code 0)) (AdapterCorrupt)]
      [(or (= code error-not-supported) (= code error-call-not-implemented))
        (UnsupportedTarget)]
      [else (HostFailure)])
    code))

;: Encode `name`, strict UTF-8, as NUL-terminated UTF-16 into `out`. Returns
;: the units before the NUL, or -1 for malformed UTF-8 (a stray or missing
;: continuation, an overlong form, a surrogate, a value past U+10FFFF) or a
;: name `out` cannot hold. Nothing is replaced.
(define (utf16-encode! [name : (& name bytes)] [out : (&mut out (Slice u16))]) : i64
  (let
    [length : i64 (byte_buf.bytes-length name)]
    [capacity : i64 (array-length out)]
    [offset : i64 0]
    [units : i64 0]
    [ok : bool true]
    (while (and ok (< offset length))
      (let
        [lead : i64 (cast (byte_buf.bytes-ref name offset) : i64)]
        [width : i64
          (cond
            [(< lead 128) 1]
            [(< lead 194) 0]
            [(< lead 224) 2]
            [(< lead 240) 3]
            [(< lead 245) 4]
            [else 0])]
        [low : i64 (cond [(= lead 224) 160] [(= lead 240) 144] [else 128])]
        [high : i64 (cond [(= lead 237) 159] [(= lead 244) 143] [else 191])]
        [value : i64
          (cond
            [(= width 2) (bit-and lead 31)]
            [(= width 3) (bit-and lead 15)]
            [else (bit-and lead 7)])]
        [index : i64 1]
        (if (or (= width 0) (> width (- length offset)))
          (set! ok false)
          (begin
            (if (= width 1)
              (set! value lead)
              unit)
            (while (and ok (< index width))
              (let
                [byte : i64
                  (cast (byte_buf.bytes-ref name (+ offset index)) : i64)]
                (if (or
                  (<
                    byte
                    (if (= index 1)
                      low
                      128))
                  (>
                    byte
                    (if (= index 1)
                      high
                      191)))
                  (set! ok false)
                  (set! value (+ (* value 64) (- byte 128))))
                (set! index (+ index 1))))
            (if ok
              (let
                [needed : i64
                  (if (> value 65535)
                    2
                    1)]
                (if (>= (+ units needed) capacity)
                  (set! ok false)
                  (begin
                    (if (= needed 1)
                      (set! (array-ref out units) (cast value : u16))
                      (let
                        [pair : i64 (- value 65536)]
                        (set!
                          (array-ref out units)
                          (cast (+ 55296 (shr pair 10)) : u16))
                        (set!
                          (array-ref out (+ units 1))
                          (cast (+ 56320 (bit-and pair 1023)) : u16))))
                    (set! units (+ units needed))
                    (set! offset (+ offset width)))))
              unit)))))
    (if (and ok (< units capacity))
      (begin
        (set! (array-ref out units) (cast 0 : u16))
        units)
      -1)))

;: Slots in the pipe table: the most connections a process holds at once.
(define slot-capacity : i64
  256)

;: Words per slot: 0 state, 1 pipe, 2 event, 3 allocation, 4 leases, 5 poison,
;: 6 pending kind, 7 pending byte count.
(define slot-words : i64
  8)

;: Slot states, the low three bits of the state word; the other bits hold the
;: slot's generation. Free and reserved slots own nothing; a live slot can be
;: leased; a closing slot waits for its lease; exactly one party claims the
;: close; a retired slot exhausted its generations.
(define state-free : i64
  0)

;: See `state-free`.
(define state-reserved : i64
  1)

;: See `state-free`.
(define state-live : i64
  2)

;: See `state-free`.
(define state-closing : i64
  3)

;: See `state-free`.
(define state-close-claimed : i64
  4)

;: See `state-free`.
(define state-retired : i64
  5)

;: Largest generation, so a token stays below 2^63.
(define generation-max : i64
  18014398509481984)

;: Poison: none; the pipe is still ours but its results are corrupt; the pipe
;: handle is not valid any more and must never be closed.
(define poison-none : i64
  0)

;: See `poison-none`.
(define poison-corrupt : i64
  1)

;: See `poison-none`.
(define poison-lost : i64
  2)

;: Pending kinds: no operation in flight, a read, a write.
(define pending-none : i64
  0)

;: See `pending-none`.
(define pending-read : i64
  1)

;: See `pending-none`.
(define pending-write : i64
  2)

;: Slices close waits for a pending operation before and after closing the pipe.
(define close-drain-slices : i64
  20)

;: Word storage of the pipe table, allocated once for the process.
(define slot-table : (__tl_dyn-array i64)
  (__tl_make-array i64 (* slot-capacity slot-words)))

;: Slot word indexes.
(define word-state : i64
  0)

;: See `word-state`.
(define word-pipe : i64
  1)

;: See `word-state`.
(define word-event : i64
  2)

;: See `word-state`.
(define word-block : i64
  3)

;: See `word-state`.
(define word-leases : i64
  4)

;: See `word-state`.
(define word-poison : i64
  5)

;: See `word-state`.
(define word-pending : i64
  6)

;: See `word-state`.
(define word-requested : i64
  7)

;: One word of one slot.
(unsafe
  (define (slot-word [slot : i64] [field : i64]) : (MutPtr i64)
    (unsafe
      (ptr-offset (__tl_array-data slot-table) (+ (* slot slot-words) field)))))

;: Atomically read one word of one slot.
(unsafe
  (define (slot-get [slot : i64] [field : i64]) : i64
    (unsafe
      (atomic-load (slot-word slot field)))))

;: Atomically store one word of one slot.
(unsafe
  (define (slot-set! [slot : i64] [field : i64] [value : i64]) : unit
    (unsafe
      (atomic-store! (slot-word slot field) value))))

;: The state word for `generation` and `state`.
(define (state-word [generation : i64] [state : i64]) : i64
  (+ (* generation 8) state))

;: Reserve a free slot for one construction attempt, or -1 when none is free.
(unsafe
  (define (slot-reserve!) : i64
    (let
      [slot : i64 0]
      [found : i64 -1]
      (while (and (< found 0) (< slot slot-capacity))
        (let
          [word : i64
            (unsafe
              (slot-get slot word-state))]
          (if (and
            (= (% word 8) state-free)
            (=
              (unsafe
                (atomic-cas!
                  (slot-word slot word-state)
                  word
                  (+ (- word state-free) state-reserved)))
              word))
            (set! found slot)
            unit)
          (set! slot (+ slot 1))))
      found)))

;: Return a reserved slot that published nothing.
(unsafe
  (define (slot-unreserve! [slot : i64]) : unit
    (unsafe
      (slot-set!
        slot
        word-state
        (-
          (unsafe
            (slot-get slot word-state))
          state-reserved)))))

;: Publish a pipe, its event and its allocation in a reserved slot under the
;: slot's next generation and return its token, or -1 after retiring a slot
;: whose generations are exhausted.
(unsafe
  (define (slot-publish! [slot : i64] [pipe : i64] [event : i64] [block : i64]) : i64
    (let
      [generation : i64
        (+
          (/
            (unsafe
              (slot-get slot word-state))
            8)
          1)]
      (if (> generation generation-max)
        (begin
          (unsafe
            (slot-set!
              slot
              word-state
              (state-word (- generation 1) state-retired)))
          -1)
        (begin
          (unsafe
            (slot-set! slot word-pipe pipe))
          (unsafe
            (slot-set! slot word-event event))
          (unsafe
            (slot-set! slot word-block block))
          (unsafe
            (slot-set! slot word-poison poison-none))
          (unsafe
            (slot-set! slot word-pending pending-none))
          (unsafe
            (slot-set! slot word-requested 0))
          (unsafe
            (slot-set! slot word-state (state-word generation state-live)))
          (+ (* generation slot-capacity) slot))))))

;: Slot of a token.
(define (token-slot [token : i64]) : i64
  (% token slot-capacity))

;: The live state word a token names, or -1 for a value no publish returns.
(define (token-word [token : i64]) : i64
  (if (or (< token slot-capacity) (> (/ token slot-capacity) generation-max))
    -1
    (state-word (/ token slot-capacity) state-live)))

;: `lease-acquire` result for a stale, closed or forged token.
(define lease-stale : i64
  -1)

;: `lease-acquire` result for a poisoned slot.
(define lease-poisoned : i64
  -2)

;: `lease-acquire` result while another call holds the slot.
(define lease-busy : i64
  -3)

;: Hold the slot a token names exclusively. A result of at least 0 is the slot,
;: held until `lease-release!`; otherwise nothing is held. The lease count is
;: raised before the state word is read and a close moves the state before it
;: reads the lease count, so either the close sees this lease or this lease
;: sees the close.
(unsafe
  (define (lease-acquire [token : i64]) : i64
    (let
      [expected : i64 (token-word token)]
      (if (< expected 0)
        lease-stale
        (let
          [slot : i64 (token-slot token)]
          [earlier : i64
            (unsafe
              (atomic-fetch-add! (slot-word slot word-leases) 1))]
          (cond
            [(not
              (=
                (unsafe
                  (slot-get slot word-state))
                expected))
              (unsafe
                (lease-release! slot))
              lease-stale]
            [(not (= earlier 0))
              (unsafe
                (lease-release! slot))
              lease-busy]
            [(not
              (=
                (unsafe
                  (slot-get slot word-poison))
                poison-none))
              (unsafe
                (lease-release! slot))
              lease-poisoned]
            [else slot]))))))

;: Drop one lease. The last lease on a closing slot performs its close; that
;: result has no caller left to receive it.
(unsafe
  (define (lease-release! [slot : i64]) : unit
    (if (=
      (unsafe
        (atomic-fetch-add! (slot-word slot word-leases) -1))
      1)
      (let
        [word : i64
          (unsafe
            (slot-get slot word-state))]
        (if (= (% word 8) state-closing)
          (begin
            (unsafe
              (slot-claim-close! slot word))
            unit)
          unit))
      unit)))

;: Raise the poison of a held slot. Poison only rises, so a racing forged lease
;: can never turn a lost handle back into one this adapter would close.
(unsafe
  (define (slot-poison! [slot : i64] [poison : i64]) : unit
    (let
      [current : i64
        (unsafe
          (slot-get slot word-poison))]
      (while (> poison current)
        (let
          [seen : i64
            (unsafe
              (atomic-cas! (slot-word slot word-poison) current poison))]
          (set!
            current
            (if (= seen current)
              poison
              seen)))))))

;: True once the operation on `block` is no longer running: its
;: `OVERLAPPED.Internal` is not `STATUS_PENDING`.
(unsafe
  (define (completed? [block : i64]) : bool
    (not
      (=
        (unsafe
          (atomic-load (int->ptr (cast block : u64) : (MutPtr i64))))
        status-pending))))

;: Wait up to `slices` bounded slices on `event` for the operation on `block`
;: to complete. True once it has.
(unsafe
  (define (settle-wait [event : i64] [block : i64] [slices : i64]) : bool
    (let
      [count : i64 0]
      (while (and
        (< count slices)
        (not
          (unsafe
            (completed? block))))
        (let
          [_waited : WinHostResult
            (unsafe
              (host call-wait-object event local_ipc.wait-slice-ms 0 0 0 0 0))]
          (set! count (+ count 1))))
      (unsafe
        (completed? block)))))

;: Claim the close of a closing slot observed at `word`. The one party whose
;: claim succeeds settles any pending operation, closes the pipe unless it was
;: lost, and frees the slot; any other party gets `Closed`, meaning the close is
;: not its to report.
(unsafe
  (define (slot-claim-close! [slot : i64] [word : i64]) : local_ipc.LocalIpcStatus
    (if (not
      (=
        (unsafe
          (atomic-cas!
            (slot-word slot word-state)
            word
            (+ (- word state-closing) state-close-claimed)))
        word))
      (Err (local_ipc.make-error (Closed) 0))
      (let
        [pipe : i64
          (unsafe
            (slot-get slot word-pipe))]
        [event : i64
          (unsafe
            (slot-get slot word-event))]
        [block : i64
          (unsafe
            (slot-get slot word-block))]
        [pending : bool
          (not
            (=
              (unsafe
                (slot-get slot word-pending))
              pending-none))]
        [lost : bool
          (=
            (unsafe
              (slot-get slot word-poison))
            poison-lost)]
        [_cancel : unit
          (if (and pending (not lost))
            (begin
              (unsafe
                (host call-cancel-io pipe block 0 0 0 0 0))
              unit)
            unit)]
        [settled-before : bool
          (or
            (not pending)
            (unsafe
              (settle-wait event block close-drain-slices)))]
        [closed : WinHostResult
          (if lost
            (WinHostResult 1 0)
            (unsafe
              (host call-close-handle pipe 0 0 0 0 0 0)))]
        [settled : bool
          (or
            settled-before
            (unsafe
              (settle-wait event block close-drain-slices)))]
        (if settled
          (begin
            (unsafe
              (host call-close-handle event 0 0 0 0 0 0))
            (unsafe
              (host call-virtual-free block 0 mem-release 0 0 0 0))
            unit)
          unit)
        (unsafe
          (slot-set! slot word-pipe 0))
        (unsafe
          (slot-set! slot word-event 0))
        (unsafe
          (slot-set! slot word-block 0))
        (unsafe
          (slot-set! slot word-pending pending-none))
        (unsafe
          (slot-set! slot word-poison poison-none))
        (unsafe
          (slot-set! slot word-state (+ (- word state-closing) state-free)))
        (cond
          [(or lost (not settled)) (Err (corrupt))]
          [(not (= closed.value 0)) (Ok)]
          [else (Err (connection-error closed.error))])))))

;: Close the connection a token names. The slot stops accepting leases first;
;: the pipe is closed now if no lease is held, else by the lease, and in that
;: case this reports `Ok`.
(unsafe
  (define (token-close! [token : i64]) : local_ipc.LocalIpcStatus
    (let
      [live : i64 (token-word token)]
      [slot : i64 (token-slot token)]
      (if (or
        (< live 0)
        (not
          (=
            (unsafe
              (atomic-cas!
                (slot-word slot word-state)
                live
                (+ (- live state-live) state-closing)))
            live)))
        (Err (local_ipc.make-error (Closed) 0))
        (if (=
          (unsafe
            (slot-get slot word-leases))
          0)
          (match (unsafe
            (slot-claim-close! slot (+ (- live state-live) state-closing)))
            [(Err failure)
              (match failure.kind
                [(Closed) (Ok)]
                [_ (Err failure)])]
            [(Ok) (Ok)])
          (Ok))))))

;: Close a construction handle exactly once. Its result is not reported: the
;: attempt's own outcome is.
(unsafe
  (define (close-construction [handle : i64]) : unit
    (unsafe
      (host call-close-handle handle 0 0 0 0 0 0))
    unit))

;: The event and allocation of one attempt's pipe, in reserved `slot`. The slot
;: is published or returned, and every resource is published or released once.
(unsafe
  (define (finish-construction [slot : i64] [pipe : i64]) : local_ipc.LocalIpcConnectStep
    (let
      [event : WinHostResult
        (unsafe
          (host call-create-event 0 1 0 0 0 0 0))]
      (if (= event.value 0)
        (begin
          (unsafe
            (close-construction pipe))
          (unsafe
            (slot-unreserve! slot))
          (ConnectFailed (construction-error event.error)))
        (let
          [block : WinHostResult
            (unsafe
              (host
                call-virtual-alloc
                0
                block-size
                mem-commit-reserve
                page-read-write
                0
                0
                0))]
          (if (= block.value 0)
            (begin
              (unsafe
                (close-construction event.value))
              (unsafe
                (close-construction pipe))
              (unsafe
                (slot-unreserve! slot))
              (ConnectFailed
                (local_ipc.make-error (ResourceExhausted) block.error)))
            (let
              [token : i64
                (unsafe
                  (slot-publish! slot pipe event.value block.value))]
              (if (< token 0)
                (begin
                  (unsafe
                    (host call-virtual-free block.value 0 mem-release 0 0 0 0))
                  (unsafe
                    (close-construction event.value))
                  (unsafe
                    (close-construction pipe))
                  (ConnectFailed (local_ipc.make-error (ResourceExhausted) 0)))
                (Connected token)))))))))

;: True when a handed buffer's live length fits its storage.
(define (buffer-sound? [buffer : (& buffer byte_buf.ByteBuf)]) : bool
  (and (>= buffer.len 0) (<= buffer.len (array-length buffer.slots))))

;: Remember the converted name of a busy pipe in `cell` for the next pause.
;:
;: Caller contract: `cell` addresses `wide-capacity` writable units.
(unsafe
  (define (remember-busy!
    [cell : i64]
    [wide : (& wide (Slice u16))]
    [units : i64]) : unit
    (let
      [index : i64 0]
      (while (<= index units)
        (unsafe
          (ptr-write!
            (ptr-cast (byte-at cell (* index 2)) : (MutPtr u16))
            (array-ref wide index)))
        (set! index (+ index 1))))))

;: Forget any remembered busy name.
;:
;: Caller contract: as for `remember-busy!`.
(unsafe
  (define (forget-busy! [cell : i64]) : unit
    (unsafe
      (ptr-write! (ptr-cast (byte-at cell 0) : (MutPtr u16)) (cast 0 : u16)))))

;: One whole construction transaction for pipe `name`. The name is checked and
;: converted here, before any host call, so this is sound for every argument.
;: A busy pipe's converted name is remembered in `cell` for the next pause.
;:
;: Caller contract: as for `remember-busy!`.
(unsafe
  (define (attempt [cell : i64] [name : (& name bytes)]) : local_ipc.LocalIpcConnectStep
    (let
      [wide : (Array u16 260) (make-array u16 260)]
      [units : i64
        (if (local_ipc.windows-pipe-bytes-valid? name)
          (utf16-encode! name (&mut wide))
          -1)]
      (unsafe
        (forget-busy! cell))
      (if (< units 0)
        (ConnectFailed (local_ipc.make-error (InvalidEndpoint) 0))
        (let
          [slot : i64
            (unsafe
              (slot-reserve!))]
          (if (< slot 0)
            (ConnectFailed (local_ipc.make-error (ResourceExhausted) 0))
            (let
              [opened : WinHostResult
                (unsafe
                  (host
                    call-create-file
                    (ptr-arg (ptr-cast (ptr-addr-of wide) : (MutPtr u8)))
                    access-read-write
                    0
                    0
                    open-existing
                    open-flags
                    0))]
              (cond
                [(= opened.value invalid-handle-value)
                  (unsafe
                    (slot-unreserve! slot))
                  (if (= opened.error error-pipe-busy)
                    (begin
                      (unsafe
                        (remember-busy! cell (& wide) units))
                      (RetryConnect))
                    (ConnectFailed (construction-error opened.error)))]
                ;; No other negative value or zero is a handle CreateFileW
                ;; returns; it is never closed.
                [(<= opened.value 0)
                  (unsafe
                    (slot-unreserve! slot))
                  (ConnectFailed (corrupt))]
                [else
                  (unsafe
                    (finish-construction slot opened.value))]))))))))

;: Adapter `connect-attempt`. Any code holding the adapter can call this with
;: any family and bytes.
;:
;: Caller contract: as for `remember-busy!`.
(unsafe
  (define (connect-attempt
    [cell : i64]
    [family : i64]
    [name : byte_buf.ByteBuf]) : local_ipc.LocalIpcConnectReply
    (let
      [step : local_ipc.LocalIpcConnectStep
        (cond
          [(not (= family local_ipc.family-windows-pipe))
            (ConnectFailed (local_ipc.make-error (UnsupportedTarget) 0))]
          [(not (buffer-sound? (& name)))
            (ConnectFailed (local_ipc.make-error (InvalidEndpoint) 0))]
          [else
            (unsafe
              (attempt cell (byte_buf.as-bytes (& name))))])]
      (local_ipc.LocalIpcConnectReply step name))))

;: Peer facts from the two server id queries. Windows has no user or group id
;: here; both ids are u32 values.
(define (peer-step
  [process-ok : i64]
  [process-id : i64]
  [session-ok : i64]
  [session-id : i64]
  [error : i64]) : local_ipc.LocalIpcPeerStep
  (if (and (not (= process-ok 0)) (not (= session-ok 0)))
    (PeerKnown (local_ipc.LocalIpcPeer process-id -1 -1 session-id))
    (PeerFailed (connection-error error))))

;: The failure for a lease result below 0.
(define (lease-failure [lease : i64]) : local_ipc.LocalIpcError
  (cond
    [(= lease lease-stale) (local_ipc.make-error (Closed) 0)]
    [(= lease lease-busy) (local_ipc.make-error (Busy) 0)]
    [else (corrupt)]))

;: Adapter `peer`: `GetNamedPipeServerProcessId` and
;: `GetNamedPipeServerSessionId`.
(define (windows-peer [_context : i64] [handle : i64]) : local_ipc.LocalIpcPeerStep
  (let
    [slot : i64
      (unsafe
        (lease-acquire handle))]
    (if (< slot 0)
      (PeerFailed (lease-failure slot))
      (let
        [ids : (Array u32 2) (make-array u32 2)]
        [ids-ptr : (MutPtr u8)
          (unsafe
            (ptr-cast (ptr-addr-of ids) : (MutPtr u8)))]
        [pipe : i64
          (unsafe
            (slot-get slot word-pipe))]
        [process : WinHostResult
          (unsafe
            (host call-server-process-id pipe (ptr-arg ids-ptr) 0 0 0 0 0))]
        [session : WinHostResult
          (if (= process.value 0)
            process
            (unsafe
              (host
                call-server-session-id
                pipe
                (ptr-arg (ptr-offset ids-ptr 4))
                0
                0
                0
                0
                0)))]
        [seen : (Array u32 2)
          (unsafe
            (ptr-read (ptr-cast ids-ptr : (Ptr (Array u32 2)))))]
        (unsafe
          (lease-release! slot))
        (peer-step
          process.value
          (cast (array-ref seen 0) : i64)
          session.value
          (cast (array-ref seen 1) : i64)
          (if (= process.value 0)
            process.error
            session.error))))))

;: A data step and the poison it leaves on the slot.
(defstruct WinIoOutcome
  (step local_ipc.LocalIpcIoStep)
  (poison i64))

;: Classify what `GetOverlappedResult` (or a failed `ReadFile`/`WriteFile`,
;: with `ok` 0 and `count` 0) reported for a request of `requested` bytes.
;: Progress is 1..`requested`; a count beyond it is corruption. A canceled or
;: `ERROR_MORE_DATA` operation keeps the progress it made. A broken pipe is
;: EOF for a read and `PeerClosed` for a write. `ERROR_IO_INCOMPLETE` is still
;: pending. A zero-byte read completion (a zero-length server write) is
;: `Interrupted`; a zero-byte write completion is corruption.
(define (completion-outcome
  [ok : i64]
  [error : i64]
  [count : i64]
  [requested : i64]
  [writing : bool]) : WinIoOutcome
  (let
    [progress : bool (and (>= count 1) (<= count requested))]
    [broken : WinIoOutcome (WinIoOutcome (IoFailed (corrupt)) poison-corrupt)]
    (cond
      [(or (< count 0) (> count requested)) broken]
      [(not (= ok 0))
        (cond
          [progress (WinIoOutcome (Progress count) poison-none)]
          [writing broken]
          [else (WinIoOutcome (Interrupted) poison-none)])]
      [(= error error-io-incomplete) (WinIoOutcome (Pending) poison-none)]
      [(or (= error error-operation-aborted) (= error error-more-data))
        (cond
          [progress (WinIoOutcome (Progress count) poison-none)]
          [(= error error-operation-aborted)
            (WinIoOutcome
              (IoFailed (local_ipc.make-error (Canceled) error))
              poison-none)]
          [else broken])]
      [(and
          (not writing)
          (or
            (= error error-broken-pipe)
            (= error error-no-data)
            (= error error-pipe-not-connected)))
        (WinIoOutcome (PeerClosed) poison-none)]
      [(= error 0) broken]
      [else
        (WinIoOutcome
          (IoFailed (connection-error error))
          (if (= error error-invalid-handle)
            poison-lost
            poison-none))])))

;: Ask `GetOverlappedResult`, without waiting, for the operation pending on the
;: held slot. A terminal result clears the pending kind, and a read's progress
;: is copied out of the staging area into `buffer` when it fits.
(define (settle-held [slot : i64] [buffer : (&mut buffer byte_buf.ByteBuf)]) : WinIoOutcome
  (let
    [count-cell : (Array u32 2) (make-array u32 2)]
    [count-ptr : (MutPtr u8)
      (unsafe
        (ptr-cast (ptr-addr-of count-cell) : (MutPtr u8)))]
    [pipe : i64
      (unsafe
        (slot-get slot word-pipe))]
    [block : i64
      (unsafe
        (slot-get slot word-block))]
    [writing : bool
      (=
        (unsafe
          (slot-get slot word-pending))
        pending-write)]
    [requested : i64
      (unsafe
        (slot-get slot word-requested))]
    [result : WinHostResult
      (unsafe
        (host call-overlapped-result pipe block (ptr-arg count-ptr) 0 0 0 0))]
    [seen : (Array u32 2)
      (unsafe
        (ptr-read (ptr-cast count-ptr : (Ptr (Array u32 2)))))]
    [outcome : WinIoOutcome
      (completion-outcome
        result.value
        result.error
        (cast (array-ref seen 0) : i64)
        requested
        writing)]
    (match outcome.step
      [(Pending) outcome]
      [(Progress count)
        (unsafe
          (slot-set! slot word-pending pending-none))
        (cond
          [writing outcome]
          [(and (buffer-sound? (& (deref buffer))) (<= count buffer.len))
            (unsafe
              (string.string-runtime-copy-bytes!
                (__tl_array-data buffer.slots)
                (ptr-cast (byte-at block staging-offset) : (Ptr u8))
                count))
            outcome]
          [else (WinIoOutcome (IoFailed (corrupt)) poison-none)])]
      [_
        (unsafe
          (slot-set! slot word-pending pending-none))
        outcome])))

;: Issue one overlapped transfer on the held slot of at most
;: `local_ipc.transfer-max` bytes of `buffer` and settle it without waiting.
(define (issue-held
  [slot : i64]
  [buffer : (&mut buffer byte_buf.ByteBuf)]
  [writing : bool]) : WinIoOutcome
  (let
    [pipe : i64
      (unsafe
        (slot-get slot word-pipe))]
    [event : i64
      (unsafe
        (slot-get slot word-event))]
    [block : i64
      (unsafe
        (slot-get slot word-block))]
    [requested : i64
      (if (< buffer.len local_ipc.transfer-max)
        buffer.len
        local_ipc.transfer-max)]
    [index : i64 0]
    (while (< index overlapped-size)
      (unsafe
        (ptr-write! (byte-at block index) (cast 0 : u8)))
      (set! index (+ index 1)))
    (unsafe
      (ptr-write!
        (ptr-cast (byte-at block overlapped-event-offset) : (MutPtr i64))
        event))
    (if writing
      (unsafe
        (string.string-runtime-copy-bytes!
          (byte-at block staging-offset)
          (ptr-cast (__tl_array-data buffer.slots) : (Ptr u8))
          requested))
      unit)
    (let
      [issued : WinHostResult
        (unsafe
          (host
            (if writing
              call-write-file
              call-read-file)
            pipe
            (ptr-arg (byte-at block staging-offset))
            requested
            0
            block
            0
            0))]
      (if (or
        (not (= issued.value 0))
        (= issued.error error-io-pending)
        (= issued.error error-more-data))
        (begin
          (unsafe
            (slot-set! slot word-requested requested))
          (unsafe
            (slot-set!
              slot
              word-pending
              (if writing
                pending-write
                pending-read)))
          (settle-held slot buffer))
        (let
          [failed : WinIoOutcome
            (completion-outcome 0 issued.error 0 requested writing)]
          (match failed.step
            [(Pending) (WinIoOutcome (IoFailed (corrupt)) poison-corrupt)]
            [_ failed]))))))

;: One transfer between the token's pipe and the live bytes of `buffer`.
(define (transfer
  [handle : i64]
  [buffer : (&mut buffer byte_buf.ByteBuf)]
  [writing : bool]) : local_ipc.LocalIpcIoStep
  (if (or (< buffer.len 1) (not (buffer-sound? (& (deref buffer)))))
    (IoFailed (local_ipc.make-error (InvalidRange) 0))
    (let
      [slot : i64
        (unsafe
          (lease-acquire handle))]
      (if (< slot 0)
        (IoFailed (lease-failure slot))
        (let
          [outcome : WinIoOutcome
            (if (=
              (unsafe
                (slot-get slot word-pending))
              pending-none)
              (issue-held slot buffer writing)
              (WinIoOutcome (IoFailed (corrupt)) poison-none))]
          (unsafe
            (slot-poison! slot outcome.poison))
          (unsafe
            (lease-release! slot))
          outcome.step)))))

;: Adapter `read-once`: one overlapped `ReadFile` into the front of `buffer`.
(define (windows-read-once
  [_context : i64]
  [handle : i64]
  [buffer : byte_buf.ByteBuf]) : local_ipc.LocalIpcIoReply
  (let
    [step : local_ipc.LocalIpcIoStep (transfer handle (&mut buffer) false)]
    (local_ipc.LocalIpcIoReply step buffer)))

;: Adapter `write-once`: one overlapped `WriteFile` of a prefix of `buffer`.
(define (windows-write-once
  [_context : i64]
  [handle : i64]
  [buffer : byte_buf.ByteBuf]) : local_ipc.LocalIpcIoReply
  (let
    [step : local_ipc.LocalIpcIoStep (transfer handle (&mut buffer) true)]
    (local_ipc.LocalIpcIoReply step buffer)))

;: `slice-ms` clamped to 1..`local_ipc.wait-slice-ms`, so no host wait is
;: unbounded or the server's default.
(define (bounded-slice [slice-ms : i64]) : i64
  (cond
    [(< slice-ms 1) 1]
    [(> slice-ms local_ipc.wait-slice-ms) local_ipc.wait-slice-ms]
    [else slice-ms]))

;: Adapter `poll-pending`: wait one bounded slice on the slot's event, then
;: settle. A failed wait on a still-running operation is corruption; the
;: operation stays recorded and close settles it.
(define (windows-poll-pending
  [_context : i64]
  [handle : i64]
  [buffer : byte_buf.ByteBuf]
  [slice-ms : i64]) : local_ipc.LocalIpcIoReply
  (let
    [slot : i64
      (unsafe
        (lease-acquire handle))]
    [step : local_ipc.LocalIpcIoStep
      (cond
        [(< slot 0) (IoFailed (lease-failure slot))]
        [(=
          (unsafe
            (slot-get slot word-pending))
          pending-none)
          (unsafe
            (lease-release! slot))
          (IoFailed (corrupt))]
        [else
          (let
            [waited : WinHostResult
              (unsafe
                (host
                  call-wait-object
                  (unsafe
                    (slot-get slot word-event))
                  (bounded-slice slice-ms)
                  0
                  0
                  0
                  0
                  0))]
            [settled : WinIoOutcome (settle-held slot (&mut buffer))]
            [outcome : WinIoOutcome
              (match settled.step
                [(Pending)
                  (if (or
                    (= waited.value wait-object-0)
                    (= waited.value wait-timeout))
                    settled
                    (WinIoOutcome (IoFailed (corrupt)) poison-corrupt))]
                [_ settled])]
            (unsafe
              (slot-poison! slot outcome.poison))
            (unsafe
              (lease-release! slot))
            outcome.step)])]
    (local_ipc.LocalIpcIoReply step buffer)))

;: Adapter `cancel-pending`: `CancelIoEx` for the slot's pending operation.
;: `ERROR_NOT_FOUND` (it already completed) needs nothing: the next poll
;: observes the completion.
(define (windows-cancel-pending [_context : i64] [handle : i64]) : unit
  (let
    [slot : i64
      (unsafe
        (lease-acquire handle))]
    (if (< slot 0)
      unit
      (begin
        (if (=
          (unsafe
            (slot-get slot word-pending))
          pending-none)
          unit
          (begin
            (unsafe
              (host
                call-cancel-io
                (unsafe
                  (slot-get slot word-pipe))
                (unsafe
                  (slot-get slot word-block))
                0
                0
                0
                0
                0))
            unit))
        (unsafe
          (lease-release! slot))))))

;: Adapter `wait-ready`. A pipe has no readiness, so a valid token is `Ready`
;: at once and the next attempt waits through `poll-pending`.
(define (windows-wait-ready
  [_context : i64]
  [handle : i64]
  [interest : i64]
  [_slice-ms : i64]) : local_ipc.LocalIpcWaitStep
  (if (not
    (or
      (= interest local_ipc.interest-read)
      (= interest local_ipc.interest-write)))
    (WaitFailed (local_ipc.make-error (InvalidRange) 0))
    (let
      [slot : i64
        (unsafe
          (lease-acquire handle))]
      (if (< slot 0)
        (WaitFailed (lease-failure slot))
        (begin
          (unsafe
            (lease-release! slot))
          (Ready))))))

;: The status of one `WaitNamedPipeW` pause. An instance became available, the
;: slice ended, or the pipe is gone (the next attempt reports it): all `Ok`.
(define (pause-status [result : WinHostResult]) : local_ipc.LocalIpcStatus
  (if (or
    (not (= result.value 0))
    (= result.error error-sem-timeout)
    (= result.error error-file-not-found))
    (Ok)
    (Err (construction-error result.error))))

;: Adapter `delay`: `WaitNamedPipeW` for one bounded slice on the name the last
;: busy attempt remembered, else `Sleep`.
;:
;: Caller contract: as for `remember-busy!`.
(unsafe
  (define (pause [cell : i64] [ms : i64]) : local_ipc.LocalIpcStatus
    (let
      [slice : i64 (bounded-slice ms)]
      (if (=
        (cast
          (unsafe
            (ptr-read (ptr-cast (byte-at cell 0) : (Ptr u16))))
          : i64)
        0)
        (begin
          (unsafe
            (host call-sleep slice 0 0 0 0 0 0))
          (Ok))
        (pause-status
          (unsafe
            (host call-wait-named-pipe cell slice 0 0 0 0 0)))))))

;: Adapter `close`.
(define (windows-close [_context : i64] [handle : i64]) : local_ipc.LocalIpcStatus
  (unsafe
    (token-close! handle)))

;: Adapter `now-ms`: checked monotonic milliseconds, -1 when unavailable.
(define (windows-now-ms [_context : i64]) : i64
  (time.ms-or (time.monotonic-ms) -1))

;: The adapter for local named pipes. Its connect and pause functions are
;: closures over one private `wide-capacity`-unit name cell, allocated with
;: them in the active arena; keep the adapter inside that arena. Its context is
;: unused. Concurrent connects through one adapter may pause on each other's
;: busy name, which is still one bounded slice.
(define (adapter) : local_ipc.LocalIpcAdapter
  (let
    [storage : (__tl_dyn-array u16) (__tl_make-array u16 wide-capacity)]
    [cell : i64
      (unsafe
        (cast (ptr->int (__tl_array-data storage)) : i64))]
    (local_ipc.LocalIpcAdapter
      0
      windows-now-ms
      (lambda ([_context : i64] [family : i64] [name : byte_buf.ByteBuf]) : local_ipc.LocalIpcConnectReply
        (unsafe
          (connect-attempt cell family name)))
      windows-peer
      windows-read-once
      windows-write-once
      windows-poll-pending
      windows-cancel-pending
      windows-wait-ready
      (lambda ([_context : i64] [ms : i64]) : local_ipc.LocalIpcStatus
        (unsafe
          (pause cell ms)))
      windows-close)))

;; Host-call injection for `typelisp test`, absent from every other build. Each
;; call number counts its calls. A scripted row replaces the `nth` call of
;; `call` (1-based, since the last reset) with `value` and `error`, after
;; writing `out` (unless -1) into that call's native output: the byte count of
;; `GetOverlappedResult`, the id of a server id query, or `OVERLAPPED.Internal`
;; of `ReadFile` and `WriteFile`. A scripted `VirtualAlloc` always fails. On
;; other targets an unscripted `VirtualAlloc` returns test-arena storage and
;; `VirtualFree` succeeds, so the slot machinery runs on every host.
;: Call numbers the counters cover.
(cfg
  test
  (define test-call-limit : i64
    16))

;: Scripted rows one test can hold.
(cfg
  test
  (define test-row-capacity : i64
    12))

;: Words per scripted row: call, nth, value, error, out, used.
(cfg
  test
  (define test-row-words : i64
    6))

;: Calls per call number.
(cfg
  test
  (define test-calls : (__tl_dyn-array i64)
    (__tl_make-array i64 test-call-limit)))

;: Scripted rows.
(cfg
  test
  (define test-rows : (__tl_dyn-array i64)
    (__tl_make-array i64 (* test-row-capacity test-row-words))))

;: Clear every counter and scripted row.
(cfg
  test
  (define (test-reset!) : unit
    (let
      [index : i64 0]
      (while (< index test-call-limit)
        (set! (array-ref test-calls index) 0)
        (set! index (+ index 1)))
      (set! index 0)
      (while (< index (* test-row-capacity test-row-words))
        (set! (array-ref test-rows index) 0)
        (set! index (+ index 1))))))

;: Calls of `call` since the last reset.
(cfg
  test
  (define (test-call-count [call : i64]) : i64
    (array-ref test-calls call)))

;: Script the `nth` call of `call`. A full script traps.
(cfg
  test
  (define (test-script!
    [call : i64]
    [nth : i64]
    [value : i64]
    [error : i64]
    [out : i64]) : unit
    (let
      [row : i64 0]
      [placed : bool false]
      (while (and (not placed) (< row test-row-capacity))
        (let
          [base : i64 (* row test-row-words)]
          (when
            (= (array-ref test-rows (+ base 1)) 0)
            (set! (array-ref test-rows base) call)
            (set! (array-ref test-rows (+ base 1)) nth)
            (set! (array-ref test-rows (+ base 2)) value)
            (set! (array-ref test-rows (+ base 3)) error)
            (set! (array-ref test-rows (+ base 4)) out)
            (set! placed true))
          (set! row (+ row 1))))
      (if placed
        unit
        (begin
          (/ 1 0)
          unit)))))

;: Write a scripted row's output into the native storage of its call.
(cfg
  test
  (unsafe
    (define (test-write-out!
      [call : i64]
      [b : i64]
      [c : i64]
      [e : i64]
      [out : i64]) : unit
      (cond
        [(= out -1) unit]
        [(= call call-overlapped-result)
          (unsafe
            (ptr-write!
              (int->ptr (cast c : u64) : (MutPtr u32))
              (cast out : u32)))]
        [(or (= call call-server-process-id) (= call call-server-session-id))
          (unsafe
            (ptr-write!
              (int->ptr (cast b : u64) : (MutPtr u32))
              (cast out : u32)))]
        [(or (= call call-read-file) (= call call-write-file))
          (unsafe
            (ptr-write! (int->ptr (cast e : u64) : (MutPtr i64)) out))]
        [else unit]))))

;: An unscripted call under `typelisp test`. Off Windows the allocation calls
;: use test-arena storage; everything else is the real host call.
(cfg
  test
  (unsafe
    (define (test-unscripted
      [call : i64]
      [a : i64]
      [b : i64]
      [c : i64]
      [d : i64]
      [e : i64]
      [f : i64]
      [g : i64]) : WinHostResult
      (cfg
        windows
        (unsafe
          (host-raw call a b c d e f g))
        (cond
          [(= call call-virtual-alloc)
            (WinHostResult
              (unsafe
                (cast
                  (ptr->int
                    (__tl_array-data (__tl_make-array u64 (/ (+ b 7) 8))))
                  : i64))
              0)]
          [(= call call-virtual-free) (WinHostResult 1 0)]
          [else
            (unsafe
              (host-raw call a b c d e f g))])))))

;: `host` under `typelisp test`.
(cfg
  test
  (unsafe
    (define (test-host
      [call : i64]
      [a : i64]
      [b : i64]
      [c : i64]
      [d : i64]
      [e : i64]
      [f : i64]
      [g : i64]) : WinHostResult
      (let
        [nth : i64 (+ (array-ref test-calls call) 1)]
        [row : i64 0]
        [scripted : i64 -1]
        (set! (array-ref test-calls call) nth)
        (while (and (< scripted 0) (< row test-row-capacity))
          (let
            [base : i64 (* row test-row-words)]
            (when
              (and
                (= (array-ref test-rows base) call)
                (= (array-ref test-rows (+ base 1)) nth)
                (= (array-ref test-rows (+ base 5)) 0))
              (set! (array-ref test-rows (+ base 5)) 1)
              (set! scripted base))
            (set! row (+ row 1))))
        (if (< scripted 0)
          (unsafe
            (test-unscripted call a b c d e f g))
          (begin
            (unsafe
              (test-write-out! call b c e (array-ref test-rows (+ scripted 4))))
            (WinHostResult
              (if (= call call-virtual-alloc)
                0
                (array-ref test-rows (+ scripted 2)))
              (array-ref test-rows (+ scripted 3)))))))))