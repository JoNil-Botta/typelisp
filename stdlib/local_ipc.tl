;# Bounded client byte streams over one explicitly selected local endpoint.
;#
;# This internal substrate connects a client to a filesystem Unix-domain socket
;# or a local Windows named pipe through an injected adapter. It performs no OS
;# calls itself, reads no environment, probes no endpoints and exposes no server
;# surface. Platform adapters and the conformance fake implement
;# `LocalIpcAdapter`; everything a caller can observe is defined here, so both
;# platforms and the fake share one contract.
;#
;# Every operation makes finite progress. Primitive reads and writes make one
;# adapter attempt. Wait-capable helpers take an absolute monotonic deadline in
;# milliseconds, a `(-> bool)` cancellation probe and a work budget, wait in
;# slices of at most 100 ms, and never issue an unbounded host wait.
;#
;# Stable results never carry endpoint text, transferred bytes, native handles
;# or host strings: an error is a kind plus a bounded numeric host code.
;#
;# The adapter is a struct of ordinary function values, so any code holding one
;# can call its functions with any arguments. No address crosses that boundary:
;# contexts, handles and slices are plain integers the adapter validates, and
;# bytes cross as owned `ByteBuf` values that each call hands back. Every
;# connection owns one transfer array of `transfer-max` bytes, and this module
;# copies between it and the caller's borrowed view.
;#
;# `connect` copies the endpoint name once and allocates one private state cell
;# in the active arena, plus the transfer array for a connected handle; keep the
;# connection inside the arena that was active when it was created. No other
;# operation allocates. A connection is cleanup-owning, so bind it with `with`.
;#
;# A connection has one effective owner. Its identity is a private pointer safe
;# code cannot forge plus the generation the value last claimed; a value built
;# from a copy of those words goes stale as soon as the other one operates.
;#
;# ```lisp test=run name=local-ipc-endpoints exit=42 stdout=""
;# (import stdlib.local_ipc)
;#
;# (define (main) : i64
;#   (if (and
;#     (local_ipc.unix-path-valid? "/run/user/1000/agent.sock")
;#     (not (local_ipc.unix-path-valid? "agent.sock"))
;#     (local_ipc.windows-pipe-valid? "\\\\.\\pipe\\agent")
;#     (not (local_ipc.windows-pipe-valid? "\\\\.\\pipe\\agent."))
;#     (not (local_ipc.windows-pipe-valid? "\\\\fileserver\\pipe\\agent")))
;#     42
;#     1))
;# ```
(import stdlib.atomic)
(import stdlib.byte_buf)
(import stdlib.string)

;: Longest accepted Unix socket path in bytes (`sun_path` minus its NUL).
(define unix-path-max : i64
  107)

;: Longest accepted Windows pipe name in bytes, including the `\\.\pipe\` prefix.
(define windows-pipe-name-max : i64
  256)

;: Longest single host wait or retry delay in milliseconds.
(define wait-slice-ms : i64
  100)

;: Largest host code retained in an error; larger or negative codes become 0.
(define host-code-max : i64
  65535)

;: Largest peer identity value an adapter may report; -1 means unavailable.
(define peer-id-max : i64
  4294967295)

;: Separate bounds for settling an already-issued operation after a stop.
(define pending-drain-slices : i64
  4)

;: Maximum duration of a single teardown wait.
(define teardown-slice-ms : i64
  5)

;: Bytes in each connection's transfer array: the most one adapter data attempt
;: moves. A longer range moves in several attempts.
(define transfer-max : i64
  16384)

;: Stable failure categories. They never depend on endpoint text or payload.
(defenum LocalIpcErrorKind
  (InvalidEndpoint)
  (Unavailable)
  (PermissionDenied)
  (Busy)
  (TimedOut)
  (Canceled)
  (PeerClosed)
  (ResourceExhausted)
  (UnsupportedTarget)
  (AdapterCorrupt)
  (Closed)
  (InvalidRange)
  (WorkExhausted)
  (PolicyRejected)
  (HostFailure))

;: One failure: a stable kind and a host code bounded to `0..host-code-max`.
(defstruct LocalIpcError
  (kind LocalIpcErrorKind)
  (host-code i64))

;: Build an error, discarding host codes outside the bounded range.
(define (make-error [kind : LocalIpcErrorKind] [host-code : i64]) : LocalIpcError
  (LocalIpcError
    kind
    (if (and (>= host-code 0) (<= host-code host-code-max))
      host-code
      0)))

;: Stable small integer for an error kind, for logs and conformance traces.
(define (error-kind-code [kind : LocalIpcErrorKind]) : i64
  (match kind
    [(InvalidEndpoint) 1]
    [(Unavailable) 2]
    [(PermissionDenied) 3]
    [(Busy) 4]
    [(TimedOut) 5]
    [(Canceled) 6]
    [(PeerClosed) 7]
    [(ResourceExhausted) 8]
    [(UnsupportedTarget) 9]
    [(AdapterCorrupt) 10]
    [(Closed) 11]
    [(InvalidRange) 12]
    [(WorkExhausted) 13]
    [(PolicyRejected) 14]
    [(HostFailure) 15]))

;: Stable text for an error kind. It names the category only.
(define (error-kind-name [kind : LocalIpcErrorKind]) : String
  (match kind
    [(InvalidEndpoint) "invalid-endpoint"]
    [(Unavailable) "unavailable"]
    [(PermissionDenied) "permission-denied"]
    [(Busy) "busy"]
    [(TimedOut) "timed-out"]
    [(Canceled) "canceled"]
    [(PeerClosed) "peer-closed"]
    [(ResourceExhausted) "resource-exhausted"]
    [(UnsupportedTarget) "unsupported-target"]
    [(AdapterCorrupt) "adapter-corrupt"]
    [(Closed) "closed"]
    [(InvalidRange) "invalid-range"]
    [(WorkExhausted) "work-exhausted"]
    [(PolicyRejected) "policy-rejected"]
    [(HostFailure) "host-failure"]))

;: Success or one failure.
(defenum LocalIpcStatus
  (:must-use)
  (Ok)
  (Err LocalIpcError))

;: Return true exactly for `LocalIpcStatus.Ok`.
(define (status-ok? [status : LocalIpcStatus]) : bool
  (match status
    [(Ok) true]
    [(Err _) false]))

;: Error kind code of a status, or 0 for success.
(define (status-kind-code [status : LocalIpcStatus]) : i64
  (match status
    [(Ok) 0]
    [(Err failure) (error-kind-code failure.kind)]))

;: Re-bound an error an adapter built. `LocalIpcError` is an ordinary struct,
;: so an adapter can put any host code in one; every adapter error passes
;: through here before a caller sees it.
(define (adapter-error [failure : LocalIpcError]) : LocalIpcError
  (make-error failure.kind failure.host-code))

;: `adapter-error` for a status an adapter returned.
(define (adapter-status [status : LocalIpcStatus]) : LocalIpcStatus
  (match status
    [(Ok) (Ok)]
    [(Err failure) (Err (adapter-error failure))]))

;: The two explicit endpoint families. There is no default and no lookup.
(defenum LocalIpcEndpoint
  (UnixPath String)
  (WindowsPipe String))

;: Adapter family number for a Unix socket path.
(define family-unix-path : i64
  0)

;: Adapter family number for a Windows named pipe.
(define family-windows-pipe : i64
  1)

;: True when `path[start..end]` is a canonical path component: non-empty and
;: neither `.` nor `..`.
(define (unix-component-valid?
  [path : (& path bytes)]
  [start : i64]
  [end : i64]) : bool
  (let
    [length : i64 (- end start)]
    (cond
      [(= length 0) false]
      [(= (cast (byte_buf.bytes-ref path start) : i64) 46)
        (not
          (or
            (= length 1)
            (and
              (= length 2)
              (= (cast (byte_buf.bytes-ref path (+ start 1)) : i64) 46))))]
      [else true])))

;: A Unix endpoint is an absolute, lexically canonical filesystem path of
;: 2..`unix-path-max` bytes: it starts with `/`, holds no NUL, and every
;: `/`-separated component is non-empty and neither `.` nor `..`, so there is
;: no repeated or trailing separator. The kernel resolves such a name the same
;: way from every working directory, and it always names a final component.
;: A leading NUL (the abstract namespace) and an empty name (an unnamed socket)
;: are rejected. The bytes are opaque, not UTF-8 text. Adapters receive names
;: as plain bytes and re-check them with this.
(define (unix-path-bytes-valid? [path : (& path bytes)]) : bool
  (let
    [length : i64 (byte_buf.bytes-length path)]
    (if (or
      (< length 2)
      (> length unix-path-max)
      (not (= (cast (byte_buf.bytes-ref path 0) : i64) 47)))
      false
      (let
        [index : i64 1]
        [start : i64 1]
        [ok : bool true]
        (while (and ok (< index length))
          (let
            [value : i64 (cast (byte_buf.bytes-ref path index) : i64)]
            (cond
              [(= value 0) (set! ok false)]
              [(= value 47)
                (set! ok (unix-component-valid? path start index))
                (set! start (+ index 1))]
              [else unit])
            (set! index (+ index 1))))
        (and ok (unix-component-valid? path start length))))))

;: `unix-path-bytes-valid?` for endpoint text.
(define (unix-path-valid? [path : (& path str)]) : bool
  (unix-path-bytes-valid? (byte_buf.str-as-bytes path)))

;: True when byte `index` of `name` equals `lower` ignoring ASCII case.
(define (byte-is-letter? [name : (& name bytes)] [index : i64] [lower : i64]) : bool
  (let
    [value : i64 (cast (byte_buf.bytes-ref name index) : i64)]
    (or (= value lower) (= value (- lower 32)))))

;: A Windows endpoint is `\\.\pipe\<name>`: the server is the local machine
;: `.`, the whole text is at most `windows-pipe-name-max` bytes, and `<name>` is
;: non-empty, holds no backslash, forward slash or NUL, and does not end in `.`
;: or a space. Win32 normalizes a `\\.\` path before opening it: `/` becomes a
;: separator, `.` and `..` segments are resolved, and trailing dots and spaces
;: are dropped. Those names would open a different pipe than the text a policy
;: saw, so they are rejected here. Remote server names are rejected too.
;: Adapters receive names as plain bytes and re-check them with this.
(define (windows-pipe-bytes-valid? [name : (& name bytes)]) : bool
  (let
    [length : i64 (byte_buf.bytes-length name)]
    (if (or (< length 10) (> length windows-pipe-name-max))
      false
      (let
        [index : i64 9]
        [last : i64 (cast (byte_buf.bytes-ref name (- length 1)) : i64)]
        [ok : bool
          (and
            (= (cast (byte_buf.bytes-ref name 0) : i64) 92)
            (= (cast (byte_buf.bytes-ref name 1) : i64) 92)
            (= (cast (byte_buf.bytes-ref name 2) : i64) 46)
            (= (cast (byte_buf.bytes-ref name 3) : i64) 92)
            (byte-is-letter? name 4 112)
            (byte-is-letter? name 5 105)
            (byte-is-letter? name 6 112)
            (byte-is-letter? name 7 101)
            (= (cast (byte_buf.bytes-ref name 8) : i64) 92)
            (not (= last 46))
            (not (= last 32)))]
        (while (and ok (< index length))
          (let
            [value : i64 (cast (byte_buf.bytes-ref name index) : i64)]
            (set!
              ok
              (and (not (= value 92)) (not (= value 47)) (not (= value 0))))
            (set! index (+ index 1))))
        ok))))

;: `windows-pipe-bytes-valid?` for endpoint text.
(define (windows-pipe-valid? [name : (& name str)]) : bool
  (windows-pipe-bytes-valid? (byte_buf.str-as-bytes name)))

;: Validate an endpoint however it was constructed. `connect` always calls this
;: before the adapter is reached.
(define (endpoint-valid? [endpoint : (& endpoint LocalIpcEndpoint)]) : bool
  (match endpoint
    [(UnixPath path) (unix-path-valid? path)]
    [(WindowsPipe name) (windows-pipe-valid? name)]))

;: Peer facts reported by the platform. Each is -1 when unavailable. They are
;: untrusted policy inputs, never authentication claims.
(defstruct LocalIpcPeer
  (process-id i64)
  (user-id i64)
  (group-id i64)
  (session-id i64))

;: A peer value with every fact unavailable.
(define (peer-unknown) : LocalIpcPeer
  (LocalIpcPeer -1 -1 -1 -1))

;: True when one peer fact is -1 or within `0..peer-id-max`.
(define (peer-fact-valid? [value : i64]) : bool
  (and (>= value -1) (<= value peer-id-max)))

;: True when every peer fact is bounded.
(define (peer-valid? [peer : LocalIpcPeer]) : bool
  (and
    (peer-fact-valid? peer.process-id)
    (peer-fact-valid? peer.user-id)
    (peer-fact-valid? peer.group-id)
    (peer-fact-valid? peer.session-id)))

;: A policy that accepts every peer.
(define (accept-any-peer [_peer : LocalIpcPeer]) : bool
  true)

;: A cancellation probe for callers without cancellation state.
(define (never-canceled) : bool
  false)

;: Cancellation for a synchronous transfer. A borrowed flag stays live for
;: the call without allocating a closure or copying the flag.
(defenum LocalIpcCancel
  (:lifetimes r)
  (Callback (-> bool))
  (AtomicFlag (& r atomic.AtomicI64Buffer)))

;: Poll the cancellation source before another data attempt or wait.
(define (canceled? [probe : (& (LocalIpcCancel r))]) : bool
  (match probe
    [(Callback check) (check)]
    [(AtomicFlag flag)
      (and
        (> (atomic.i64-buffer-length flag) 0)
        (!= (atomic.atomic-i64-load flag 0) 0))]))

;: One adapter connect attempt. `RetryConnect` means no connection exists and
;: the adapter holds no native resource from this attempt: it destroyed the
;: construction handle (full backlog, busy pipe, interrupted connect).
(defenum LocalIpcConnectStep
  (:must-use)
  (Connected i64)
  (RetryConnect)
  (ConnectFailed LocalIpcError))

;: A connect attempt's step and the name buffer it hands back.
(defstruct LocalIpcConnectReply
  (step LocalIpcConnectStep)
  (name byte_buf.ByteBuf))

;: Peer facts for a connected handle.
(defenum LocalIpcPeerStep
  (:must-use)
  (PeerKnown LocalIpcPeer)
  (PeerFailed LocalIpcError))

;: One adapter data attempt. `Pending` means the adapter issued an operation
;: that is still running on storage the adapter owns. It stays in flight until
;: `poll-pending` reports a terminal step for it.
(defenum LocalIpcIoStep
  (:must-use)
  (Progress i64)
  (WouldBlock)
  (Interrupted)
  (PeerClosed)
  (Pending)
  (IoFailed LocalIpcError))

;: A data or poll step and the buffer it hands back.
(defstruct LocalIpcIoReply
  (step LocalIpcIoStep)
  (buffer byte_buf.ByteBuf))

;: One bounded readiness wait.
(defenum LocalIpcWaitStep
  (:must-use)
  (Ready)
  (NotReady)
  (WaitInterrupted)
  (WaitFailed LocalIpcError))

;: Readiness interest for reads.
(define interest-read : i64
  0)

;: Readiness interest for writes.
(define interest-write : i64
  1)

;: The injected capability. Its functions are ordinary safe function values, so
;: whoever holds an adapter can call them with any arguments, and an adapter must
;: be memory-safe for every argument its signature admits. No address crosses
;: this boundary: `context`, handles, families, interests and slices are plain
;: integers the adapter validates and never treats as addresses, and bytes
;: cross as owned buffers that each call hands back in its reply.
;:
;: - `now-ms context`: monotonic milliseconds, negative when unavailable.
;: - `connect-attempt context family name`: `name` holds the endpoint bytes,
;:   already validated; hand it back unchanged.
;: - `peer context handle`
;: - `read-once context handle buffer`: one host attempt reading at most
;:   `(byte_buf.len buffer)` bytes into the front of `buffer`.
;: - `write-once context handle buffer`: one host attempt writing a prefix of
;:   the live bytes of `buffer`.
;: - `poll-pending context handle buffer slice-ms`: wait at most `slice-ms` for
;:   the operation that returned `Pending`; `Pending` again means still running.
;:   `buffer` covers the same range as the original request, and a read that
;:   completes here delivers its bytes into it.
;: - `cancel-pending context handle`: request cancellation. It is not
;:   completion: the operation stays in flight until a terminal poll.
;: - `wait-ready context handle interest slice-ms`
;: - `delay context ms`: one bounded pause between connect attempts. An error
;:   ends the connect with that error.
;: - `close context handle`: called exactly once per published handle.
;:
;: An adapter never keeps a buffer, or its storage, after the call that handed
;: it over returns. An operation it reports `Pending` runs on storage the
;: adapter owns until its terminal step.
(defstruct LocalIpcAdapter
  (context i64)
  (now-ms (-> i64 i64))
  (connect-attempt (-> i64 i64 byte_buf.ByteBuf LocalIpcConnectReply))
  (peer (-> i64 i64 LocalIpcPeerStep))
  (read-once (-> i64 i64 byte_buf.ByteBuf LocalIpcIoReply))
  (write-once (-> i64 i64 byte_buf.ByteBuf LocalIpcIoReply))
  (poll-pending (-> i64 i64 byte_buf.ByteBuf i64 LocalIpcIoReply))
  (cancel-pending (-> i64 i64 unit))
  (wait-ready (-> i64 i64 i64 i64 LocalIpcWaitStep))
  (delay (-> i64 i64 LocalIpcStatus))
  (close (-> i64 i64 LocalIpcStatus)))

;: Private connection state. `handle` is -1 once closed or never connected;
;: `result` is the construction outcome and `closed` the explicit close result.
(defstruct LocalIpcConnectionState
  (:opaque)
  (handle i64)
  (adapter LocalIpcAdapter)
  (peer LocalIpcPeer)
  (result LocalIpcStatus)
  (closed LocalIpcStatus))

;: Words of raw storage one state occupies. The cell is that many words, then
;: one generation word, then the connection's transfer array.
(define (state-words) : i64
  (/ (+ (comptime (size-of (type LocalIpcConnectionState))) 7) 8))

;: Words one transfer array handle occupies.
(define (transfer-words) : i64
  (/ (+ (comptime (size-of (type (__tl_dyn-array u8)))) 7) 8))

;: The generation word of a state cell.
(unsafe
  (define (state-generation-ptr [state : (MutPtr LocalIpcConnectionState)]) : (MutPtr
      i64)
    (unsafe
      (ptr-offset (ptr-cast state : (MutPtr i64)) (state-words)))))

;: The transfer-array slot of a state cell.
(unsafe
  (define (state-transfer-ptr [state : (MutPtr LocalIpcConnectionState)]) : (MutPtr
      (__tl_dyn-array u8))
    (unsafe
      (ptr-cast
        (ptr-offset (state-generation-ptr state) 1)
        : (MutPtr (__tl_dyn-array u8))))))

;: Move the transfer array out of a cell. The caller puts it, or the array an
;: adapter handed back in its place, back with `transfer-put!` before the cell
;: is used again.
(unsafe
  (define (transfer-take [state : (MutPtr LocalIpcConnectionState)]) : (__tl_dyn-array
      u8)
    (unsafe
      (ptr-read (state-transfer-ptr state)))))

;: Store the transfer array of a cell.
(unsafe
  (define (transfer-put!
    [state : (MutPtr LocalIpcConnectionState)]
    [slots : (__tl_dyn-array u8)]) : unit
    (unsafe
      (ptr-write! (state-transfer-ptr state) slots))))

;: Allocate one private cell at generation 0. Safe code cannot forge the
;: pointer it returns.
(unsafe
  (define (state-new
    [handle : i64]
    [adapter : LocalIpcAdapter]
    [peer : LocalIpcPeer]
    [result : LocalIpcStatus]
    [transfer : (__tl_dyn-array u8)]) : (MutPtr LocalIpcConnectionState)
    ;; The state holds function values, which have no zero initializer, so the
    ;; cell is raw 8-byte-aligned storage that is written before it is read.
    ;; `__tl_make-array` zero-fills, which is the initial generation.
    (let
      [words : (__tl_dyn-array u64)
        (__tl_make-array u64 (+ (+ (state-words) 1) (transfer-words)))]
      [state : (MutPtr LocalIpcConnectionState)
        (unsafe
          (ptr-cast (__tl_array-data words) : (MutPtr LocalIpcConnectionState)))]
      (unsafe
        (ptr-write!
          state
          (LocalIpcConnectionState
            handle
            adapter
            peer
            result
            (Err (make-error (Closed) 0)))))
      (unsafe
        (transfer-put! state transfer))
      state)))

;: Close one state exactly once. The handle is poisoned before the adapter is
;: called, so a second close, and lexical cleanup after an explicit close, find
;: nothing to do.
(unsafe
  (define (state-close [state : (MutPtr LocalIpcConnectionState)]) : LocalIpcStatus
    (if (ptr-null? state)
      (Err (make-error (Closed) 0))
      (let
        [current : LocalIpcConnectionState
          (unsafe
            (ptr-read state))]
        ;; Scalars are copied out before the cell is poisoned: a memory-class
        ;; `ptr-read` result still shares storage with its pointee (#7900), so
        ;; `current.handle` read after the write below would already be -1.
        [handle : i64 current.handle]
        [context : i64 current.adapter.context]
        [close-handle : (-> i64 i64 LocalIpcStatus) current.adapter.close]
        (if (< handle 0)
          (Err (make-error (Closed) 0))
          (begin
            (unsafe
              (ptr-write!
                state
                (LocalIpcConnectionState
                  -1
                  current.adapter
                  current.peer
                  current.result
                  current.closed)))
            (let
              [outcome : LocalIpcStatus
                (adapter-status (close-handle context handle))]
              (unsafe
                (ptr-write!
                  state
                  (LocalIpcConnectionState
                    -1
                    current.adapter
                    current.peer
                    current.result
                    outcome)))
              outcome)))))))

;: The identity a connection value holds: the private cell and the generation
;: this value last claimed it at. TypeLisp has no private fields, so safe code
;: can copy these two words into a second `LocalIpcConnection`. The generation
;: makes that harmless: every mutating operation atomically advances the cell's
;: generation from the value's own, so as soon as one of two such values
;: operates, closes or is cleaned up, the other is stale. A stale value fails
;: with `Closed` before dispatch and its cleanup does nothing, which keeps one
;: effective owner, one in-flight operation and exactly one adapter close.
(defstruct LocalIpcOwner
  (state (MutPtr LocalIpcConnectionState))
  (generation i64))

;: Atomically advance the cell from `generation`. True when this value was the
;: current owner; it must then record `generation + 1`.
(unsafe
  (define (owner-claim
    [state : (MutPtr LocalIpcConnectionState)]
    [generation : i64]) : bool
    (if (ptr-null? state)
      false
      (=
        (unsafe
          (atomic-cas! (state-generation-ptr state) generation (+ generation 1)))
        generation))))

;: Cleanup-field adapter: lexical cleanup is idempotent and reports nothing. A
;: stale owner closes nothing.
(unsafe
  (define (owner-cleanup [owner : LocalIpcOwner]) : unit
    (if (unsafe
      (owner-claim owner.state owner.generation))
      (begin
        (let
          [_close-status
            (unsafe
              (state-close owner.state))]
          unit)
        unit)
      unit)))

;: Move-only, cleanup-owning client connection. One operation at a time: every
;: operation takes `&mut`. It cannot be cloned.
(defstruct LocalIpcConnection
  (:cleanup cleanup-local-ipc-connection)
  (owner LocalIpcOwner (:cleanup owner-cleanup)))

;: Claim the cell for one mutating operation. False for a stale value.
(define (claim! [connection : (&mut connection LocalIpcConnection)]) : bool
  (let
    [generation : i64 connection.owner.generation]
    (if (unsafe
      (owner-claim connection.owner.state generation))
      (begin
        (set!
          connection.owner
          (LocalIpcOwner connection.owner.state (+ generation 1)))
        true)
      false)))

;: True when this value still is the cell's current owner.
(define (current? [connection : (& connection LocalIpcConnection)]) : bool
  (if (ptr-null? connection.owner.state)
    false
    (=
      (unsafe
        (ptr-read (state-generation-ptr connection.owner.state)))
      connection.owner.generation)))

;: Construction outcome: `Ok` for a usable connection, otherwise why `connect`
;: failed. It does not change when the connection is closed later.
(define (connection-result [connection : (& connection LocalIpcConnection)]) : LocalIpcStatus
  (if (not (current? connection))
    (Err (make-error (Closed) 0))
    (let
      [current : LocalIpcConnectionState
        (unsafe
          (ptr-read connection.owner.state))]
      current.result)))

;: True while the connection holds an open handle.
(define (connection-open? [connection : (& connection LocalIpcConnection)]) : bool
  (if (not (current? connection))
    false
    (let
      [current : LocalIpcConnectionState
        (unsafe
          (ptr-read connection.owner.state))]
      (>= current.handle 0))))

;: Peer facts captured at connect time, or all -1 for a failed connection.
(define (connection-peer [connection : (& connection LocalIpcConnection)]) : LocalIpcPeer
  (if (not (current? connection))
    (peer-unknown)
    (let
      [current : LocalIpcConnectionState
        (unsafe
          (ptr-read connection.owner.state))]
      current.peer)))

;: Close explicitly. The handle is poisoned, the adapter's close runs exactly
;: once and its result is returned. Closing again, or closing through a stale
;: value, reports `Closed`.
(define (close! [connection : (&mut connection LocalIpcConnection)]) : LocalIpcStatus
  (if (claim! connection)
    (unsafe
      (state-close connection.owner.state))
    (Err (make-error (Closed) 0))))

;: A failed connection: no handle, an empty transfer array, `failure` as its
;: construction result.
(define (failed-connection
  [adapter : LocalIpcAdapter]
  [failure : LocalIpcError]) : LocalIpcConnection
  (LocalIpcConnection
    (LocalIpcOwner
      (unsafe
        (state-new
          -1
          adapter
          (peer-unknown)
          (Err failure)
          (__tl_make-array u8 0)))
      0)))

;: Why a wait-capable helper must stop before another host attempt, checked in
;: the contract's precedence order: cancellation, then an expired or
;: unavailable deadline, then the work budget.
(define (stop-reason
  [adapter : (& adapter LocalIpcAdapter)]
  [deadline-ms : i64]
  [cancel-check : (& (LocalIpcCancel r))]
  [work-left : i64]) : LocalIpcStatus
  (if (canceled? cancel-check)
    (Err (make-error (Canceled) 0))
    (let
      [now : i64 (adapter.now-ms adapter.context)]
      (cond
        [(< now 0) (Err (make-error (UnsupportedTarget) 0))]
        [(>= now deadline-ms) (Err (make-error (TimedOut) 0))]
        [(<= work-left 0) (Err (make-error (WorkExhausted) 0))]
        [else (Ok)]))))

;: The next wait slice: the time left to the deadline, at most `wait-slice-ms`
;: and at least 1. Recomputed from the clock after every wake.
(define (next-slice-ms
  [adapter : (& adapter LocalIpcAdapter)]
  [deadline-ms : i64]) : i64
  (let
    [left : i64 (- deadline-ms (adapter.now-ms adapter.context))]
    (cond [(< left 1) 1] [(> left wait-slice-ms) wait-slice-ms] [else left])))

;: One connect attempt. The validated name is copied into the cell's transfer
;: slot first, so every attempt hands the adapter exactly those bytes; a buffer
;: handed back too short to hold them is adapter corruption.
(unsafe
  (define (connect-once
    [state : (MutPtr LocalIpcConnectionState)]
    [adapter : (& adapter LocalIpcAdapter)]
    [family : i64]
    [name : (& name bytes)]) : LocalIpcConnectStep
    (let
      [slots : (__tl_dyn-array u8)
        (unsafe
          (transfer-take state))]
      [length : i64 (byte_buf.bytes-length name)]
      (if (< (array-length slots) length)
        (begin
          (unsafe
            (transfer-put! state slots))
          (ConnectFailed (make-error (AdapterCorrupt) 0)))
        (begin
          (unsafe
            (string.string-runtime-copy-bytes!
              (__tl_array-data slots)
              (byte_buf.bytes-data name)
              length))
          (let
            [reply : LocalIpcConnectReply
              (adapter.connect-attempt
                adapter.context
                family
                (byte_buf.ByteBuf slots length))]
            [step : LocalIpcConnectStep reply.step]
            (unsafe
              (transfer-put! state reply.name.slots))
            step))))))

;: Write the final state of a cell `connect` allocated and hand out the only
;: connection value for it.
(unsafe
  (define (state-publish
    [state : (MutPtr LocalIpcConnectionState)]
    [handle : i64]
    [adapter : LocalIpcAdapter]
    [peer : LocalIpcPeer]
    [result : LocalIpcStatus]) : LocalIpcConnection
    (unsafe
      (ptr-write!
        state
        (LocalIpcConnectionState
          handle
          adapter
          peer
          result
          (Err (make-error (Closed) 0)))))
    (LocalIpcConnection (LocalIpcOwner state 0))))

;: Connect to `endpoint`. The endpoint is validated first; an invalid one never
;: reaches the adapter. Each attempt consumes one unit of `work-budget`. After
;: `RetryConnect` the helper re-checks cancellation, deadline and budget, pauses
;: for one bounded slice and makes a fresh attempt; a pause the adapter reports
;: failed ends the connect with that error. A connected handle is
;: published only after its bounded peer facts pass `policy`; otherwise it is
;: closed exactly once and the connection reports the failure.
;:
;: The result is always a connection value. Inspect `connection-result`.
(define (connect
  [adapter : LocalIpcAdapter]
  [endpoint : (& endpoint LocalIpcEndpoint)]
  [policy : (-> LocalIpcPeer bool)]
  [deadline-ms : i64]
  [cancel-check : (-> bool)]
  [work-budget : i64]) : LocalIpcConnection
  (if (not (endpoint-valid? endpoint))
    (failed-connection adapter (make-error (InvalidEndpoint) 0))
    (let
      [family : i64
        (match endpoint
          [(UnixPath _) family-unix-path]
          [(WindowsPipe _) family-windows-pipe])]
      [name : (& endpoint str)
        (match endpoint
          [(UnixPath path) path]
          [(WindowsPipe pipe) pipe])]
      [name-bytes : (& endpoint bytes) (byte_buf.str-as-bytes name)]
      ;; The cell comes first: while attempts run, its transfer slot holds the
      ;; name buffer that goes to the adapter and back.
      [state : (MutPtr LocalIpcConnectionState)
        (unsafe
          (state-new
            -1
            adapter
            (peer-unknown)
            (Err (make-error (Closed) 0))
            (__tl_make-array u8 (byte_buf.bytes-length name-bytes))))]
      [work-left : i64 work-budget]
      [handle : i64 -1]
      [outcome : LocalIpcStatus (Ok)]
      [running : bool true]
      (while running
        (let
          [stop : LocalIpcStatus
            (stop-reason
              (& adapter)
              deadline-ms
              (& (Callback cancel-check))
              work-left)]
          (if (not (status-ok? stop))
            (begin
              (set! outcome stop)
              (set! running false))
            (begin
              (set! work-left (- work-left 1))
              (match (unsafe
                (connect-once state (& adapter) family name-bytes))
                [(Connected connected)
                  (if (< connected 0)
                    (set! outcome (Err (make-error (AdapterCorrupt) 0)))
                    (set! handle connected))
                  (set! running false)]
                [(RetryConnect)
                  (let
                    [again : LocalIpcStatus
                      (stop-reason
                        (& adapter)
                        deadline-ms
                        (& (Callback cancel-check))
                        work-left)]
                    [paused : LocalIpcStatus
                      (if (status-ok? again)
                        (adapter-status
                          (adapter.delay
                            adapter.context
                            (next-slice-ms (& adapter) deadline-ms)))
                        again)]
                    (unless
                      (status-ok? paused)
                      (set! outcome paused)
                      (set! running false)))]
                [(ConnectFailed failure)
                  (set! outcome (Err (adapter-error failure)))
                  (set! running false)])))))
      (if (< handle 0)
        (unsafe
          (state-publish
            state
            -1
            adapter
            (peer-unknown)
            (match outcome
              [(Err _) outcome]
              [(Ok) (Err (make-error (AdapterCorrupt) 0))])))
        (match (adapter.peer adapter.context handle)
          [(PeerFailed failure)
            (let
              [_close-status (adapter.close adapter.context handle)]
              unit)
            (unsafe
              (state-publish
                state
                -1
                adapter
                (peer-unknown)
                (Err (adapter-error failure))))]
          [(PeerKnown peer)
            (cond
              [(not (peer-valid? peer))
                (let
                  [_close-status (adapter.close adapter.context handle)]
                  unit)
                (unsafe
                  (state-publish
                    state
                    -1
                    adapter
                    (peer-unknown)
                    (Err (make-error (AdapterCorrupt) 0))))]
              [(not (policy peer))
                (let
                  [_close-status (adapter.close adapter.context handle)]
                  unit)
                (unsafe
                  (state-publish
                    state
                    -1
                    adapter
                    (peer-unknown)
                    (Err (make-error (PolicyRejected) 0))))]
              [else
                (unsafe
                  (transfer-put! state (__tl_make-array u8 transfer-max)))
                (unsafe
                  (state-publish state handle adapter peer (Ok)))])])))))

;: Result of one primitive read or write. `Done n` has `n >= 1`, except that a
;: zero-length view yields `Done 0` without a host call.
(defenum LocalIpcIoResult
  (:must-use)
  (Done i64)
  (WouldBlock)
  (Interrupted)
  (Eof)
  (Failed LocalIpcError))

;: Turn one terminal adapter step into a result. A count outside `1..requested`
;: is adapter corruption, never progress.
(define (io-result-from-step [step : LocalIpcIoStep] [requested : i64]) : LocalIpcIoResult
  (match step
    [(Progress count)
      (if (and (>= count 1) (<= count requested))
        (Done count)
        (Failed (make-error (AdapterCorrupt) 0)))]
    [(WouldBlock) (WouldBlock)]
    [(Interrupted) (Interrupted)]
    [(PeerClosed) (Eof)]
    [(Pending) (Failed (make-error (AdapterCorrupt) 0))]
    [(IoFailed failure) (Failed failure)]))

;: The step of one adapter data attempt and the byte count it was asked for.
(defstruct LocalIpcAttempt
  (step LocalIpcIoStep)
  (requested i64))

;: Clear settled staging bytes. Caller guarantees the range is writable
;: and no asynchronous operation still uses it.
(unsafe
  (define (wipe-staging! [data : (MutPtr u8)] [count : i64]) : unit
    (let
      [index : i64 0]
      (while (< index count)
        (unsafe
          (ptr-write! (ptr-offset data index) (cast 0 : u8)))
        (+= index 1)))))

;: Return the scratch array to the cell after clearing its used prefix.
(unsafe
  (define (transfer-wipe-put!
    [state : (MutPtr LocalIpcConnectionState)]
    [slots : (__tl_dyn-array u8)]
    [used : i64]) : unit
    (let
      [capacity (array-length slots)]
      (unsafe
        (wipe-staging!
          (__tl_array-data slots)
          (if (< used capacity)
            used
            capacity))
        (transfer-put! state slots)))))

;: Finish one adapter data or poll call. The handed-back buffer becomes the
;: cell's transfer array again, an adapter-built error is re-bounded, and a
;: read's reported count is copied from the buffer to `addr`. A count outside
;: `1..requested`, or one the handed-back buffer cannot hold, is adapter
;: corruption and copies nothing.
;:
;: Caller contract: `addr..addr+requested` lies in a live view the caller may
;: write for this call.
(unsafe
  (define (settle-reply
    [state : (MutPtr LocalIpcConnectionState)]
    [reply : LocalIpcIoReply]
    [writing : bool]
    [addr : i64]
    [requested : i64]) : LocalIpcIoStep
    (let
      [reported : LocalIpcIoStep reply.step]
      [slots : (__tl_dyn-array u8) reply.buffer.slots]
      [step : LocalIpcIoStep
        (match reported
          [(Progress count)
            (if (and
              (>= count 1)
              (<= count requested)
              (<= count (array-length slots)))
              (begin
                (if writing
                  unit
                  (unsafe
                    (string.string-runtime-copy-bytes!
                      (int->ptr (cast addr : u64) : (MutPtr u8))
                      (ptr-cast (__tl_array-data slots) : (Ptr u8))
                      count)))
                (Progress count))
              (IoFailed (make-error (AdapterCorrupt) 0)))]
          [(IoFailed failure) (IoFailed (adapter-error failure))]
          [(WouldBlock) (WouldBlock)]
          [(Interrupted) (Interrupted)]
          [(PeerClosed) (PeerClosed)]
          [(Pending) (Pending)])]
      (match step
        [(Pending)
          (unsafe
            (transfer-put! state slots))]
        [_
          (unsafe
            (transfer-wipe-put! state slots requested))])
      step)))

;: One raw adapter attempt on an open connection and a non-empty range. It
;: moves at most the transfer array's length: a write copies its bytes into the
;: array first, and a read's bytes are copied out by `settle-reply`. An empty
;: transfer array (an adapter handed back one it could not use) is adapter
;: corruption without a host call.
;:
;: Caller contract: `addr..addr+length` lies in a live view the caller may read
;: (writing) or write (reading) for this call.
(unsafe
  (define (io-attempt
    [state : (MutPtr LocalIpcConnectionState)]
    [current : (& current LocalIpcConnectionState)]
    [writing : bool]
    [addr : i64]
    [length : i64]) : LocalIpcAttempt
    (let
      [slots : (__tl_dyn-array u8)
        (unsafe
          (transfer-take state))]
      [capacity : i64 (array-length slots)]
      [requested : i64
        (if (< length capacity)
          length
          capacity)]
      (if (< requested 1)
        (begin
          (unsafe
            (transfer-put! state slots))
          (LocalIpcAttempt (IoFailed (make-error (AdapterCorrupt) 0)) 0))
        (begin
          (if writing
            (unsafe
              (string.string-runtime-copy-bytes!
                (__tl_array-data slots)
                (int->ptr (cast addr : u64) : (Ptr u8))
                requested))
            unit)
          (let
            [buffer : byte_buf.ByteBuf (byte_buf.ByteBuf slots requested)]
            [reply : LocalIpcIoReply
              (if writing
                (current.adapter.write-once
                  current.adapter.context
                  current.handle
                  buffer)
                (current.adapter.read-once
                  current.adapter.context
                  current.handle
                  buffer))]
            (LocalIpcAttempt
              (unsafe
                (settle-reply state reply writing addr requested))
              requested)))))))

;: One poll of the operation the adapter reported `Pending`, handing over the
;: transfer array for the original request of `requested` bytes (fewer if the
;: adapter handed back a shorter array).
;:
;: Caller contract: as for `io-attempt`, for `addr..addr+requested`.
(unsafe
  (define (poll-once
    [state : (MutPtr LocalIpcConnectionState)]
    [adapter : (& adapter LocalIpcAdapter)]
    [handle : i64]
    [writing : bool]
    [addr : i64]
    [requested : i64]
    [slice-ms : i64]) : LocalIpcIoStep
    (let
      [slots : (__tl_dyn-array u8)
        (unsafe
          (transfer-take state))]
      [capacity : i64 (array-length slots)]
      [covered : i64
        (if (< requested capacity)
          requested
          capacity)]
      [reply : LocalIpcIoReply
        (adapter.poll-pending
          adapter.context
          handle
          (byte_buf.ByteBuf slots covered)
          slice-ms)]
      (unsafe
        (settle-reply state reply writing addr covered)))))

;: Request cancellation of a pending operation and give the adapter a short,
;: separate window to
;: settle it. Positive progress that wins the race is kept. If the adapter
;: does not settle within the drain bound, close takes responsibility for
;: storage the host can still access.
;:
;: Caller contract: as for `io-attempt`, for `addr..addr+requested`.
(unsafe
  (define (drain-pending
    [connection : (&mut connection LocalIpcConnection)]
    [adapter : (& adapter LocalIpcAdapter)]
    [handle : i64]
    [writing : bool]
    [addr : i64]
    [requested : i64]) : LocalIpcIoResult
    (let
      [state : (MutPtr LocalIpcConnectionState) connection.owner.state]
      [slices : i64 0]
      [step : LocalIpcIoStep (Pending)]
      [pending : bool true]
      (adapter.cancel-pending adapter.context handle)
      (while (and pending (< slices pending-drain-slices))
        (set!
          step
          (unsafe
            (poll-once
              state
              adapter
              handle
              writing
              addr
              requested
              teardown-slice-ms)))
        (set! slices (+ slices 1))
        (set!
          pending
          (match step
            [(Pending) true]
            [_ false])))
      (if pending
        (begin
          ;; Only the adapter's own staging can still be in use.
          (unsafe
            (transfer-wipe-put! state (transfer-take state) requested))
          (let
            [_close-status (close! connection)]
            unit)
          (Failed (make-error (AdapterCorrupt) 0)))
        (io-result-from-step step requested)))))

;: One primitive attempt on an address range that is already validated. The
;: value must still own the cell: a stale value fails with `Closed` here. A
;: primitive makes exactly one attempt, so an operation the adapter leaves
;: pending is canceled at once and drained to its terminal completion.
;:
;: Caller contract: as for `io-attempt`.
(unsafe
  (define (io-once
    [connection : (&mut connection LocalIpcConnection)]
    [writing : bool]
    [addr : i64]
    [length : i64]) : LocalIpcIoResult
    (if (not (claim! connection))
      (Failed (make-error (Closed) 0))
      (let
        [state : (MutPtr LocalIpcConnectionState) connection.owner.state]
        [current : LocalIpcConnectionState
          (unsafe
            (ptr-read state))]
        (cond
          [(< current.handle 0) (Failed (make-error (Closed) 0))]
          [(= length 0) (Done 0)]
          [else
            (let
              [attempt : LocalIpcAttempt
                (unsafe
                  (io-attempt state (& current) writing addr length))]
              (match attempt.step
                [(Pending)
                  (unsafe
                    (drain-pending
                      connection
                      (& current.adapter)
                      current.handle
                      writing
                      addr
                      attempt.requested))]
                [_ (io-result-from-step attempt.step attempt.requested)]))])))))

;: True when `start..start+count` lies inside a view of `length` bytes.
(define (range-valid? [length : i64] [start : i64] [count : i64]) : bool
  (and (>= start 0) (>= count 0) (<= start length) (<= count (- length start))))

;: Read once into `view[start..start+count]`. An invalid range, a closed
;: connection and a zero count are decided without a host call. One attempt
;: moves at most `transfer-max` bytes.
(define (read-some!
  [connection : (&mut connection LocalIpcConnection)]
  [view : (&mut view bytes)]
  [start : i64]
  [count : i64]) : LocalIpcIoResult
  (if (not (range-valid? (byte_buf.bytes-mut-length view) start count))
    (Failed (make-error (InvalidRange) 0))
    (unsafe
      (io-once
        connection
        false
        (+ (cast (ptr->int (byte_buf.bytes-mut-data view)) : i64) start)
        count))))

;: Write once from `view[start..start+count]`, with the same pre-dispatch checks
;: and per-attempt bound as `read-some!`.
(define (write-some!
  [connection : (&mut connection LocalIpcConnection)]
  [view : (& view bytes)]
  [start : i64]
  [count : i64]) : LocalIpcIoResult
  (if (not (range-valid? (byte_buf.bytes-length view) start count))
    (Failed (make-error (InvalidRange) 0))
    (unsafe
      (io-once
        connection
        true
        (+ (cast (ptr->int (byte_buf.bytes-data view)) : i64) start)
        count))))

;: Bytes completed by a whole-buffer helper and why it stopped. `status` is
;: `Ok` only when every requested byte was transferred. Unused I/O work
;: can be carried into the next transfer of a multi-part operation.
(defstruct LocalIpcTransfer
  (count i64)
  (status LocalIpcStatus)
  (work-left i64))

;: A wait-capable result together with the work budget it left unused.
(defstruct LocalIpcWaitOutcome
  (result LocalIpcIoResult)
  (work-left i64))

;: Wait for an operation the adapter reported `Pending`. While cancellation,
;: deadline and budget allow, it polls in bounded slices, each consuming one
;: unit of work. When a stop reason appears it issues no new data operation: it
;: requests cancellation and drains to the terminal completion, because the
;: operation is in flight until then. The stop reason is the result, unless
;: positive progress won the race or the adapter proved corrupt while draining.
;:
;: Caller contract: as for `io-attempt`, for `addr..addr+requested`.
(unsafe
  (define (wait-pending
    [connection : (&mut connection LocalIpcConnection)]
    [adapter : (& adapter LocalIpcAdapter)]
    [handle : i64]
    [writing : bool]
    [addr : i64]
    [requested : i64]
    [deadline-ms : i64]
    [cancel-check : (& (LocalIpcCancel r))]
    [work-budget : i64]) : LocalIpcWaitOutcome
    (let
      [state : (MutPtr LocalIpcConnectionState) connection.owner.state]
      [work-left : i64 work-budget]
      [result : LocalIpcIoResult (WouldBlock)]
      [running : bool true]
      (while running
        (match (stop-reason adapter deadline-ms cancel-check work-left)
          [(Err failure)
            (let
              [drained : LocalIpcIoResult
                (unsafe
                  (drain-pending
                    connection
                    adapter
                    handle
                    writing
                    addr
                    requested))]
              [stopped
                (if (canceled? cancel-check)
                  (make-error (Canceled) 0)
                  failure)]
              (set!
                result
                (match drained
                  [(Done _) drained]
                  [(Failed drain-failure)
                    (match drain-failure.kind
                      [(AdapterCorrupt) drained]
                      [_ (Failed stopped)])]
                  [_ (Failed stopped)]))
              (set! running false))]
          [(Ok)
            (set! work-left (- work-left 1))
            (let
              [step : LocalIpcIoStep
                (unsafe
                  (poll-once
                    state
                    adapter
                    handle
                    writing
                    addr
                    requested
                    (next-slice-ms adapter deadline-ms)))]
              (match step
                [(Pending) unit]
                [_
                  (set! result (io-result-from-step step requested))
                  (set! running false)]))]))
      (LocalIpcWaitOutcome result work-left))))

;: One wait-capable transfer of at least one byte of an address range. It
;: retries only `WouldBlock` (after one bounded readiness wait) and
;: `Interrupted`. Before every host attempt it applies `stop-reason`, so
;: cancellation beats timeout and an expired deadline beats a new attempt.
;: Progress that an attempt already committed is returned even if cancellation
;: became visible meanwhile.
;:
;: Caller contract: as for `io-attempt`.
(unsafe
  (define (io-wait
    [connection : (&mut connection LocalIpcConnection)]
    [writing : bool]
    [addr : i64]
    [length : i64]
    [deadline-ms : i64]
    [cancel-check : (& (LocalIpcCancel r))]
    [work-budget : i64]) : LocalIpcWaitOutcome
    (if (not (claim! connection))
      (LocalIpcWaitOutcome (Failed (make-error (Closed) 0)) work-budget)
      (let
        [state : (MutPtr LocalIpcConnectionState) connection.owner.state]
        [current : LocalIpcConnectionState
          (unsafe
            (ptr-read state))]
        [work-left : i64 work-budget]
        [result : LocalIpcIoResult (WouldBlock)]
        [running : bool true]
        (cond
          [(< current.handle 0)
            (set! result (Failed (make-error (Closed) 0)))
            (set! running false)]
          [(= length 0)
            (set! result (Done 0))
            (set! running false)]
          [else unit])
        (while running
          (match (stop-reason
            (& current.adapter)
            deadline-ms
            cancel-check
            work-left)
            [(Err failure)
              (set! result (Failed failure))
              (set! running false)]
            [(Ok)
              (set! work-left (- work-left 1))
              (let
                [attempt : LocalIpcAttempt
                  (unsafe
                    (io-attempt state (& current) writing addr length))]
                [outcome : LocalIpcIoResult
                  (match attempt.step
                    [(Pending)
                      (let
                        [waited : LocalIpcWaitOutcome
                          (unsafe
                            (wait-pending
                              connection
                              (& current.adapter)
                              current.handle
                              writing
                              addr
                              attempt.requested
                              deadline-ms
                              cancel-check
                              work-left))]
                        (set! work-left waited.work-left)
                        waited.result)]
                    [_ (io-result-from-step attempt.step attempt.requested)])]
                (match outcome
                  [(Interrupted) unit]
                  [(WouldBlock)
                    (match (stop-reason
                      (& current.adapter)
                      deadline-ms
                      cancel-check
                      work-left)
                      [(Err failure)
                        (set! result (Failed failure))
                        (set! running false)]
                      [(Ok)
                        (set! work-left (- work-left 1))
                        (match (current.adapter.wait-ready
                          current.adapter.context
                          current.handle
                          (if writing
                            interest-write
                            interest-read)
                          (next-slice-ms (& current.adapter) deadline-ms))
                          [(WaitFailed failure)
                            (set! result (Failed (adapter-error failure)))
                            (set! running false)]
                          [_ unit])])]
                  [_
                    (set! result outcome)
                    (set! running false)]))]))
        (LocalIpcWaitOutcome result work-left)))))

;: Wait-capable read of at least one byte into `view[start..start+count]`.
(define (read-wait!
  [connection : (&mut connection LocalIpcConnection)]
  [view : (&mut view bytes)]
  [start : i64]
  [count : i64]
  [deadline-ms : i64]
  [cancel-check : (-> bool)]
  [work-budget : i64]) : LocalIpcIoResult
  (if (not (range-valid? (byte_buf.bytes-mut-length view) start count))
    (Failed (make-error (InvalidRange) 0))
    (let
      [outcome : LocalIpcWaitOutcome
        (unsafe
          (io-wait
            connection
            false
            (+ (cast (ptr->int (byte_buf.bytes-mut-data view)) : i64) start)
            count
            deadline-ms
            (& (Callback cancel-check))
            work-budget))]
      outcome.result)))

;: Wait-capable write of at least one byte from `view[start..start+count]`.
(define (write-wait!
  [connection : (&mut connection LocalIpcConnection)]
  [view : (& view bytes)]
  [start : i64]
  [count : i64]
  [deadline-ms : i64]
  [cancel-check : (-> bool)]
  [work-budget : i64]) : LocalIpcIoResult
  (if (not (range-valid? (byte_buf.bytes-length view) start count))
    (Failed (make-error (InvalidRange) 0))
    (let
      [outcome : LocalIpcWaitOutcome
        (unsafe
          (io-wait
            connection
            true
            (+ (cast (ptr->int (byte_buf.bytes-data view)) : i64) start)
            count
            deadline-ms
            (& (Callback cancel-check))
            work-budget))]
      outcome.result)))

;: Transfer the whole range, keeping the completed count. One budget covers the
;: whole transfer: every host attempt and readiness wait consumes a unit, so it
;: terminates. It stops on cancellation, timeout, EOF, error and budget
;: exhaustion, and `status` is `Ok` only when every byte was transferred.
;:
;: Caller contract: as for `io-attempt`.
(unsafe
  (define (io-all
    [connection : (&mut connection LocalIpcConnection)]
    [writing : bool]
    [addr : i64]
    [length : i64]
    [deadline-ms : i64]
    [cancel-check : (& (LocalIpcCancel r))]
    [work-budget : i64]) : LocalIpcTransfer
    (let
      [done : i64 0]
      [work-left : i64 work-budget]
      [status : LocalIpcStatus (Ok)]
      ;; A zero-length transfer still asks `io-wait` once: it answers `Done 0`
      ;; without a host call, or `Closed` for a closed or stale connection, so
      ;; the whole-buffer helpers agree with the primitives.
      [running : bool true]
      (while running
        (let
          [outcome : LocalIpcWaitOutcome
            (unsafe
              (io-wait
                connection
                writing
                (+ addr done)
                (- length done)
                deadline-ms
                cancel-check
                work-left))]
          (set! work-left outcome.work-left)
          (match outcome.result
            [(Done count)
              (set! done (+ done count))
              (set! running (< done length))]
            [(Eof)
              (set! status (Err (make-error (PeerClosed) 0)))
              (set! running false)]
            [(Failed failure)
              (set! status (Err failure))
              (set! running false)]
            [_
              (set! status (Err (make-error (AdapterCorrupt) 0)))
              (set! running false)])))
      (LocalIpcTransfer done status work-left))))

;: Read exactly `count` bytes into `view[start..start+count]`.
(define (read-exact-with-cancel!
  [connection : (&mut connection LocalIpcConnection)]
  [view : (&mut view bytes)]
  [start : i64]
  [count : i64]
  [deadline-ms : i64]
  [cancel-check : (& (LocalIpcCancel r))]
  [work-budget : i64]) : LocalIpcTransfer
  (if (not (range-valid? (byte_buf.bytes-mut-length view) start count))
    (LocalIpcTransfer 0 (Err (make-error (InvalidRange) 0)) work-budget)
    (unsafe
      (io-all
        connection
        false
        (+ (cast (ptr->int (byte_buf.bytes-mut-data view)) : i64) start)
        count
        deadline-ms
        cancel-check
        work-budget))))

;: Transfer with a caller-provided cancellation callback.
(define (read-exact!
  [connection : (&mut connection LocalIpcConnection)]
  [view : (&mut view bytes)]
  [start : i64]
  [count : i64]
  [deadline-ms : i64]
  [cancel-check : (-> bool)]
  [work-budget : i64]) : LocalIpcTransfer
  (read-exact-with-cancel!
    connection
    view
    start
    count
    deadline-ms
    (& (Callback cancel-check))
    work-budget))

;: Write all `count` bytes of `view[start..start+count]`.
(define (write-all-with-cancel!
  [connection : (&mut connection LocalIpcConnection)]
  [view : (& view bytes)]
  [start : i64]
  [count : i64]
  [deadline-ms : i64]
  [cancel-check : (& (LocalIpcCancel r))]
  [work-budget : i64]) : LocalIpcTransfer
  (if (not (range-valid? (byte_buf.bytes-length view) start count))
    (LocalIpcTransfer 0 (Err (make-error (InvalidRange) 0)) work-budget)
    (unsafe
      (io-all
        connection
        true
        (+ (cast (ptr->int (byte_buf.bytes-data view)) : i64) start)
        count
        deadline-ms
        cancel-check
        work-budget))))

;: Transfer with a caller-provided cancellation callback.
(define (write-all!
  [connection : (&mut connection LocalIpcConnection)]
  [view : (& view bytes)]
  [start : i64]
  [count : i64]
  [deadline-ms : i64]
  [cancel-check : (-> bool)]
  [work-budget : i64]) : LocalIpcTransfer
  (write-all-with-cancel!
    connection
    view
    start
    count
    deadline-ms
    (& (Callback cancel-check))
    work-budget))