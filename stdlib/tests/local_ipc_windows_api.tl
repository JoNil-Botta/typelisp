;; stdlib.local_ipc_windows under `typelisp test` on both hosts. The name
;; grammar, UTF-16 conversion, ABI constants and every result classification
;; run everywhere, and so does the slot machinery, driven through the adapter's
;; scripted host calls with fake handles off Windows. On Windows the pipe cases
;; are hermetic: the server is this process, through a test-only
;; `CreateNamedPipeW` fixture under a per-process pipe name.
(import stdlib.byte_buf)
(import stdlib.local_ipc)
(import stdlib.local_ipc_slots as slots)
(import stdlib.local_ipc_windows as windows)
(cfg (all test windows) (import stdlib.str_cat))
(import stdlib.string)
(import stdlib.test)
(import stdlib.time)

;; Error kind codes (`local_ipc.error-kind-code`).
(define kind-invalid-endpoint : i64
  1)
(define kind-unavailable : i64
  2)
(define kind-permission-denied : i64
  3)
(define kind-busy : i64
  4)
(define kind-timed-out : i64
  5)
(define kind-canceled : i64
  6)
(define kind-peer-closed : i64
  7)
(define kind-resource-exhausted : i64
  8)
(define kind-unsupported-target : i64
  9)
(define kind-adapter-corrupt : i64
  10)
(define kind-closed : i64
  11)
(define kind-invalid-range : i64
  12)
(define kind-host-failure : i64
  15)

(define (now) : i64
  (time.ms-or (time.monotonic-ms) 0))

(define (error-code [kind : i64] [host-code : i64]) : i64
  (+ (* kind 100000) host-code))

(define (failure-code [failure : local_ipc.LocalIpcError]) : i64
  (error-code (local_ipc.error-kind-code failure.kind) failure.host-code))

;; 0 for success, otherwise kind * 100000 + host code.
(define (status-code [status : local_ipc.LocalIpcStatus]) : i64
  (match status
    [(Ok) 0]
    [(Err failure) (failure-code failure)]))

;; Progress n is n; WouldBlock -1, Interrupted -2, PeerClosed -3, Pending -4;
;; a failure is minus its `error-code`.
(define (io-step-code [step : local_ipc.LocalIpcIoStep]) : i64
  (match step
    [(Progress count) count]
    [(WouldBlock) -1]
    [(Interrupted) -2]
    [(PeerClosed) -3]
    [(Pending) -4]
    [(IoFailed failure) (- 0 (failure-code failure))]))

;; Done n is n; WouldBlock -1, Interrupted -2, Eof -3; a failure is minus its
;; `error-code`.
(define (io-result-code [result : local_ipc.LocalIpcIoResult]) : i64
  (match result
    [(Done count) count]
    [(WouldBlock) -1]
    [(Interrupted) -2]
    [(Eof) -3]
    [(Failed failure) (- 0 (failure-code failure))]))

;; Ready 0, NotReady 1, WaitInterrupted 2; a failure is its `error-code`.
(define (wait-code [step : local_ipc.LocalIpcWaitStep]) : i64
  (match step
    [(Ready) 0]
    [(NotReady) 1]
    [(WaitInterrupted) 2]
    [(WaitFailed failure) (failure-code failure)]))

;; Connected 0, RetryConnect 1; a failure is its `error-code`.
(define (connect-code [step : local_ipc.LocalIpcConnectStep]) : i64
  (match step
    [(Connected _) 0]
    [(RetryConnect) 1]
    [(ConnectFailed failure) (failure-code failure)]))

(define (connection-code
  [connection : (& connection local_ipc.LocalIpcConnection)]) : i64
  (status-code (local_ipc.connection-result connection)))

;; A fresh buffer holding the bytes of `text`.
(define (text-buffer [text : (& text str)]) : byte_buf.ByteBuf
  (let
    [length : i64 (string.string-length text)]
    [slots : (__tl_dyn-array u8) (__tl_make-array u8 length)]
    [index : i64 0]
    (while (< index length)
      (set! (array-ref slots index) (cast (string.string-ref text index) : u8))
      (set! index (+ index 1)))
    (byte_buf.from-array slots)))

;; A buffer of `count` bytes holding `prefix` followed by `tail`.
(define (bytes-buffer [prefix : (& prefix str)] [tail : (& tail (Slice i64))]) : byte_buf.ByteBuf
  (let
    [head : i64 (string.string-length prefix)]
    [slots : (__tl_dyn-array u8) (__tl_make-array u8 (+ head (length tail)))]
    [index : i64 0]
    (while (< index head)
      (set!
        (array-ref slots index)
        (cast (string.string-ref prefix index) : u8))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index (length tail))
      (set! (array-ref slots (+ head index)) (cast (array-ref tail index) : u8))
      (set! index (+ index 1)))
    (byte_buf.from-array slots)))

(define (zero-buffer [count : i64]) : byte_buf.ByteBuf
  (byte_buf.from-array (__tl_make-array u8 count)))

;; UTF-16 units of `buffer`'s bytes, or -1.
(define (encode-count [buffer : (& buffer byte_buf.ByteBuf)]) : i64
  (let
    [wide : (Array u16 260) (make-array u16 260)]
    (windows.utf16-encode! (byte_buf.as-bytes buffer) (&mut wide))))

;; Host calls of every kind since the last reset.
(cfg
  test
  (define (all-host-calls) : i64
    (let
      [call : i64 1]
      [total : i64 0]
      (while (<= call windows.call-virtual-free)
        (set! total (+ total (windows.test-call-count call)))
        (set! call (+ call 1)))
      total)))

;; Pipe-table slots not free.
(define (busy-slots) : i64
  (let
    [slot : i64 0]
    [busy : i64 0]
    (while (< slot slots.slot-capacity)
      (if (unsafe
        (slots.slot-free? (& windows.pipe-table) slot))
        unit
        (set! busy (+ busy 1)))
      (set! slot (+ slot 1)))
    busy))

;; One direct adapter connect attempt for `name`: the token, or minus the
;; step's `connect-code` (-1 for RetryConnect).
(define (direct-connect
  [adapter : (& adapter local_ipc.LocalIpcAdapter)]
  [name : (& name str)]) : i64
  (let
    [reply : local_ipc.LocalIpcConnectReply
      (adapter.connect-attempt
        0
        local_ipc.family-windows-pipe
        (text-buffer name))]
    (match reply.step
      [(Connected token) token]
      [_ (- 0 (connect-code reply.step))])))

(define (check-completion
  [ok : i64]
  [error : i64]
  [count : i64]
  [writing : bool]
  [step : i64]
  [poison : i64]
  [message : String]) : unit
  (let
    [outcome : windows.WinIoOutcome
      (windows.completion-outcome ok error count 8 writing)]
    (test.assert-i64-eq
      (io-step-code outcome.step)
      step
      (string.copy (& message)))
    (test.assert-i64-eq outcome.poison poison message)))

;; Native layouts and Win32 constants the adapter depends on.
(test
  local-ipc-windows-abi
  (test.assert-i64-eq windows.access-read-write 3221225472 "GENERIC_READ|WRITE")
  (test.assert-i64-eq windows.open-existing 3 "OPEN_EXISTING")
  (test.assert-i64-eq
    windows.open-flags
    (+ 1073741824 (+ 1048576 65536))
    "OVERLAPPED|SQOS_PRESENT|IDENTIFICATION")
  (test.assert-i64-eq windows.overlapped-size 32 "OVERLAPPED size")
  (test.assert-i64-eq windows.overlapped-event-offset 24 "hEvent")
  (test.assert-i64-eq windows.status-pending 259 "STATUS_PENDING")
  (test.assert-i64-eq windows.wait-timeout 258 "WAIT_TIMEOUT")
  (test.assert-i64-eq windows.wait-failed 4294967295 "WAIT_FAILED")
  (test.assert-i64-eq windows.mem-commit-reserve 12288 "MEM_COMMIT|RESERVE")
  (test.assert-i64-eq windows.mem-release 32768 "MEM_RELEASE")
  (test.assert-i64-eq
    windows.block-size
    (+ windows.staging-offset local_ipc.transfer-max)
    "block")
  (test.assert-true
    (>= windows.staging-offset windows.overlapped-size)
    "staging after OVERLAPPED")
  (test.assert-true
    (> windows.wide-capacity (+ local_ipc.windows-pipe-name-max 1))
    "name storage keeps its last unit"))

;; The bytes grammar, strict UTF-8 to UTF-16 conversion, and names an attempt
;; rejects before any host call.
(test
  local-ipc-windows-names
  (let
    [_reset : unit (windows.test-reset!)]
    [adapter : local_ipc.LocalIpcAdapter (windows.adapter)]
    [invalid : i64 (- 0 (error-code kind-invalid-endpoint 0))]
    [prefix : String "\\\\.\\pipe\\"]
    [two : (Array i64 2) (array 195 169)]
    [three : (Array i64 3) (array 226 130 172)]
    [four : (Array i64 4) (array 240 159 152 128)]
    [overlong : (Array i64 2) (array 192 128)]
    [overlong-three : (Array i64 3) (array 224 128 128)]
    [surrogate : (Array i64 3) (array 237 160 128)]
    [too-high : (Array i64 4) (array 244 144 128 128)]
    [truncated : (Array i64 2) (array 226 130)]
    [stray : (Array i64 1) (array 128)]
    [lead-f5 : (Array i64 4) (array 245 128 128 128)]
    (test.assert-i64-eq
      (encode-count (& (text-buffer "\\\\.\\pipe\\agent")))
      14
      "ascii")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& two))))
      10
      "two-byte")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& three))))
      10
      "three-byte")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& four))))
      11
      "surrogate pair")
    (let
      [wide : (Array u16 260) (make-array u16 260)]
      [pair : byte_buf.ByteBuf (bytes-buffer (& prefix) (& four))]
      [units : i64
        (windows.utf16-encode! (byte_buf.as-bytes (& pair)) (&mut wide))]
      (test.assert-i64-eq units 11 "pair units")
      (test.assert-i64-eq (cast (array-ref wide 9) : i64) 55357 "high")
      (test.assert-i64-eq (cast (array-ref wide 10) : i64) 56832 "low")
      (test.assert-i64-eq (cast (array-ref wide 11) : i64) 0 "NUL"))
    (let
      [short : (Array u16 4) (make-array u16 4)]
      [text : byte_buf.ByteBuf (text-buffer "abcd")]
      (test.assert-i64-eq
        (windows.utf16-encode! (byte_buf.as-bytes (& text)) (&mut short))
        -1
        "no room for NUL"))
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& overlong))))
      -1
      "overlong")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& overlong-three))))
      -1
      "overlong three")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& surrogate))))
      -1
      "surrogate")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& too-high))))
      -1
      "past U+10FFFF")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& truncated))))
      -1
      "truncated")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& stray))))
      -1
      "stray continuation")
    (test.assert-i64-eq
      (encode-count (& (bytes-buffer (& prefix) (& lead-f5))))
      -1
      "lead F5")
    (test.assert-true
      (local_ipc.windows-pipe-valid? "\\\\.\\PiPe\\x")
      "case-insensitive pipe")
    (test.assert-i64-eq
      (direct-connect (& adapter) "\\\\server\\pipe\\agent")
      invalid
      "remote")
    (test.assert-i64-eq
      (direct-connect (& adapter) "\\\\?\\pipe\\agent")
      invalid
      "device escape")
    (test.assert-i64-eq
      (direct-connect (& adapter) "\\\\.\\pipe\\")
      invalid
      "empty")
    (test.assert-i64-eq
      (direct-connect (& adapter) "\\\\.\\pipe\\a\\b")
      invalid
      "separator")
    (test.assert-i64-eq
      (direct-connect (& adapter) "\\\\.\\pipe\\a/b")
      invalid
      "slash")
    (test.assert-i64-eq
      (direct-connect (& adapter) "\\\\.\\pipe\\agent.")
      invalid
      "trailing dot")
    (test.assert-i64-eq
      (direct-connect (& adapter) "\\\\.\\mailslot\\agent")
      invalid
      "not a pipe")
    (test.assert-i64-eq
      (direct-connect (& adapter) "/tmp/agent.sock")
      invalid
      "unix path")
    (let
      [reply : local_ipc.LocalIpcConnectReply
        (adapter.connect-attempt
          0
          local_ipc.family-windows-pipe
          (bytes-buffer (& prefix) (& surrogate)))]
      [forged : local_ipc.LocalIpcConnectReply
        (adapter.connect-attempt
          0
          local_ipc.family-windows-pipe
          (byte_buf.ByteBuf (__tl_make-array u8 2) 90))]
      [family : local_ipc.LocalIpcConnectReply
        (adapter.connect-attempt
          0
          local_ipc.family-unix-path
          (text-buffer "\\\\.\\pipe\\agent"))]
      [long : local_ipc.LocalIpcConnectReply
        (adapter.connect-attempt
          0
          local_ipc.family-windows-pipe
          (bytes-buffer (& prefix) (& (make-array i64 248))))]
      (test.assert-i64-eq
        (connect-code reply.step)
        (error-code kind-invalid-endpoint 0)
        "malformed UTF-8")
      (test.assert-i64-eq
        (connect-code forged.step)
        (error-code kind-invalid-endpoint 0)
        "forged length")
      (test.assert-i64-eq forged.name.len 90 "name back")
      (test.assert-i64-eq
        (connect-code family.step)
        (error-code kind-unsupported-target 0)
        "unix family")
      (test.assert-i64-eq
        (connect-code long.step)
        (error-code kind-invalid-endpoint 0)
        "overlong"))
    (test.assert-i64-eq (all-host-calls) 0 "no host call")
    (test.assert-i64-eq (busy-slots) 0 "no slot")))

;; Every raw result classification, as tables.
(test
  local-ipc-windows-mappings
  (let
    [corrupt : i64 (- 0 (error-code kind-adapter-corrupt 0))]
    (check-completion 1 0 3 false 3 0 "read progress")
    (check-completion 1 0 8 true 8 0 "write full")
    (check-completion 1 0 0 false -2 0 "zero-byte read")
    (check-completion 1 0 0 true corrupt 1 "zero-byte write")
    (check-completion 1 0 9 false corrupt 1 "read over")
    (check-completion 0 windows.error-io-incomplete 0 false -4 0 "incomplete")
    (check-completion
      0
      windows.error-operation-aborted
      0
      false
      (- 0 (error-code kind-canceled 995))
      0
      "canceled")
    (check-completion
      0
      windows.error-operation-aborted
      2
      true
      2
      0
      "progress wins cancellation")
    (check-completion
      0
      windows.error-operation-aborted
      9
      true
      corrupt
      1
      "canceled over")
    (check-completion 0 windows.error-more-data 5 false 5 0 "more data")
    (check-completion
      0
      windows.error-more-data
      0
      false
      corrupt
      1
      "more nothing")
    (check-completion 0 windows.error-broken-pipe 0 false -3 0 "read EOF")
    (check-completion 0 windows.error-pipe-not-connected 0 false -3 0 "gone")
    (check-completion
      0
      windows.error-broken-pipe
      0
      true
      (- 0 (error-code kind-peer-closed 109))
      0
      "write broken")
    (check-completion
      0
      windows.error-no-data
      0
      true
      (- 0 (error-code kind-peer-closed 232))
      0
      "write closing")
    (check-completion
      0
      windows.error-invalid-handle
      0
      false
      (- 0 (error-code kind-adapter-corrupt 6))
      2
      "lost handle")
    (check-completion 0 0 0 false corrupt 1 "no code")
    (check-completion 0 5 -1 false corrupt 1 "negative count")
    (check-completion
      0
      59
      0
      false
      (- 0 (error-code kind-host-failure 59))
      0
      "other")
    (test.assert-i64-eq
      (failure-code (windows.construction-error windows.error-file-not-found))
      (error-code kind-unavailable 2)
      "not found")
    (test.assert-i64-eq
      (failure-code (windows.construction-error windows.error-access-denied))
      (error-code kind-permission-denied 5)
      "denied")
    (test.assert-i64-eq
      (failure-code (windows.construction-error windows.error-bad-pathname))
      (error-code kind-invalid-endpoint 161)
      "bad path")
    (test.assert-i64-eq
      (failure-code
        (windows.construction-error windows.error-no-system-resources))
      (error-code kind-resource-exhausted 1450)
      "resources")
    (test.assert-i64-eq
      (failure-code
        (windows.construction-error windows.error-call-not-implemented))
      (error-code kind-unsupported-target 120)
      "unsupported")
    (test.assert-i64-eq
      (failure-code (windows.construction-error 0))
      (error-code kind-adapter-corrupt 0)
      "construction without code")
    (test.assert-i64-eq
      (failure-code (windows.connection-error windows.error-broken-pipe))
      (error-code kind-peer-closed 109)
      "broken")
    (test.assert-i64-eq
      (failure-code (windows.connection-error windows.error-invalid-handle))
      (error-code kind-adapter-corrupt 6)
      "invalid handle")
    (test.assert-i64-eq
      (status-code (windows.pause-status (windows.WinHostResult 1 0)))
      0
      "pause available")
    (test.assert-i64-eq
      (status-code
        (windows.pause-status
          (windows.WinHostResult 0 windows.error-sem-timeout)))
      0
      "pause slice ended")
    (test.assert-i64-eq
      (status-code
        (windows.pause-status
          (windows.WinHostResult 0 windows.error-file-not-found)))
      0
      "pause pipe gone")
    (test.assert-i64-eq
      (status-code (windows.pause-status (windows.WinHostResult 0 0)))
      (error-code kind-adapter-corrupt 0)
      "corrupt pause")
    (test.assert-i64-eq
      (status-code
        (windows.pause-status
          (windows.WinHostResult 0 windows.error-access-denied)))
      (error-code kind-permission-denied 5)
      "pause denied")
    (match (windows.peer-step 1 4294967295 1 7 0)
      [(PeerKnown peer)
        (test.assert-i64-eq peer.process-id 4294967295 "pid")
        (test.assert-i64-eq peer.user-id -1 "no uid")
        (test.assert-i64-eq peer.group-id -1 "no gid")
        (test.assert-i64-eq peer.session-id 7 "session")
        (test.assert-true (local_ipc.peer-valid? peer) "bounded")]
      [(PeerFailed _) (test.assert-true false "peer facts")])
    (match (windows.peer-step 1 5 0 0 windows.error-broken-pipe)
      [(PeerKnown _) (test.assert-true false "session failure")]
      [(PeerFailed failure)
        (test.assert-i64-eq
          (failure-code failure)
          (error-code kind-peer-closed 109)
          "peer failure")])
    (test.assert-i64-eq (windows.bounded-slice 0) 1 "slice floor")
    (test.assert-i64-eq (windows.bounded-slice -5) 1 "negative slice")
    (test.assert-i64-eq (windows.bounded-slice 40) 40 "slice")
    (test.assert-i64-eq (windows.bounded-slice 5000) 100 "slice ceiling")))

;; Calls on tokens no publish returned, and unsound buffers, fail without a
;; host call.
(test
  local-ipc-windows-forged-tokens
  (let
    [_reset : unit (windows.test-reset!)]
    [adapter : local_ipc.LocalIpcAdapter (windows.adapter)]
    [buffer : byte_buf.ByteBuf (zero-buffer 4)]
    [closed : i64 (error-code kind-closed 0)]
    [range : i64 (- 0 (error-code kind-invalid-range 0))]
    (test.assert-i64-eq (status-code (adapter.close 0 -1)) closed "close -1")
    (test.assert-i64-eq (status-code (adapter.close 0 0)) closed "close 0")
    (test.assert-i64-eq
      (status-code (adapter.close 0 255))
      closed
      "close generation 0")
    (test.assert-i64-eq
      (status-code (adapter.close 0 9223372036854775807))
      closed
      "close max")
    (test.assert-i64-eq
      (wait-code (adapter.wait-ready 0 256 0 10))
      closed
      "wait")
    (test.assert-i64-eq
      (wait-code (adapter.wait-ready 0 256 2 10))
      (error-code kind-invalid-range 0)
      "wait interest")
    (adapter.cancel-pending 0 257)
    (match (adapter.peer 0 257)
      [(PeerKnown _) (test.assert-true false "peer")]
      [(PeerFailed failure)
        (test.assert-i64-eq (failure-code failure) closed "peer")])
    (let
      [reply : local_ipc.LocalIpcIoReply (adapter.read-once 0 258 buffer)]
      [read-code : i64 (io-step-code reply.step)]
      [again : local_ipc.LocalIpcIoReply
        (adapter.write-once 0 259 reply.buffer)]
      [write-code : i64 (io-step-code again.step)]
      [pending : local_ipc.LocalIpcIoReply
        (adapter.poll-pending 0 259 again.buffer 10)]
      [forged : local_ipc.LocalIpcIoReply
        (adapter.read-once 0 256 (byte_buf.ByteBuf (__tl_make-array u8 2) 64))]
      [empty : local_ipc.LocalIpcIoReply
        (adapter.write-once 0 256 (zero-buffer 0))]
      (test.assert-i64-eq read-code (- 0 closed) "read")
      (test.assert-i64-eq write-code (- 0 closed) "write")
      (test.assert-i64-eq (io-step-code pending.step) (- 0 closed) "poll")
      (test.assert-i64-eq (byte_buf.len (& pending.buffer)) 4 "buffer back")
      (test.assert-i64-eq (io-step-code forged.step) range "forged length")
      (test.assert-i64-eq (io-step-code empty.step) range "empty"))
    (test.assert-i64-eq (all-host-calls) 0 "no host call")))

;; Off Windows every host call is unsupported.
(cfg
  (all test (not windows))
  (test
    local-ipc-windows-unsupported-off-windows
    (let
      [_reset : unit (windows.test-reset!)]
      [endpoint : local_ipc.LocalIpcEndpoint (WindowsPipe "\\\\.\\pipe\\agent")]
      (with
        ([connection
            (local_ipc.connect
              (windows.adapter)
              (& endpoint)
              local_ipc.accept-any-peer
              (+ (now) 1000)
              local_ipc.never-canceled
              4)
            local_ipc.cleanup-local-ipc-connection])
        (test.assert-i64-eq
          (connection-code (& connection))
          (error-code kind-unsupported-target 120)
          "unsupported target")
        (test.assert-i64-eq (busy-slots) 0 "slot returned")))))

;; Script a fake pipe handle and event for the next construction.
(cfg
  (all test (not windows))
  (define (script-construction!) : unit
    (windows.test-script! windows.call-create-file 1 4100 0 -1)
    (windows.test-script! windows.call-create-event 1 4200 0 -1)))

;; A contract connect over scripted host calls: busy once, a pause, a fake
;; pipe, peer ids; a pending read completing through two slices; a corrupt
;; count that poisons the slot; and one close of each handle.
(cfg
  (all test (not windows))
  (test
    local-ipc-windows-scripted-connection
    (let
      [_reset : unit (windows.test-reset!)]
      [endpoint : local_ipc.LocalIpcEndpoint (WindowsPipe "\\\\.\\pipe\\agent")]
      [buffer : byte_buf.ByteBuf (zero-buffer 8)]
      (windows.test-script!
        windows.call-create-file
        1
        windows.invalid-handle-value
        windows.error-pipe-busy
        -1)
      (windows.test-script!
        windows.call-wait-named-pipe
        1
        0
        windows.error-sem-timeout
        -1)
      (windows.test-script! windows.call-create-file 2 4100 0 -1)
      (windows.test-script! windows.call-create-event 1 4200 0 -1)
      (windows.test-script! windows.call-server-process-id 1 1 0 1234)
      (windows.test-script! windows.call-server-session-id 1 1 0 7)
      (with
        ([connection
            (local_ipc.connect
              (windows.adapter)
              (& endpoint)
              local_ipc.accept-any-peer
              (+ (now) 5000)
              local_ipc.never-canceled
              8)
            local_ipc.cleanup-local-ipc-connection])
        (test.assert-i64-eq (connection-code (& connection)) 0 "connected")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-create-file)
          2
          "two attempts")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-wait-named-pipe)
          1
          "one pause on the busy name")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-sleep)
          0
          "no plain sleep")
        (let
          [peer : local_ipc.LocalIpcPeer
            (local_ipc.connection-peer (& connection))]
          (test.assert-i64-eq peer.process-id 1234 "server pid")
          (test.assert-i64-eq peer.session-id 7 "server session"))
        (windows.test-reset!)
        (windows.test-script!
          windows.call-read-file
          1
          0
          windows.error-io-pending
          -1)
        (windows.test-script!
          windows.call-overlapped-result
          1
          0
          windows.error-io-incomplete
          -1)
        (windows.test-script!
          windows.call-wait-object
          1
          windows.wait-timeout
          0
          -1)
        (windows.test-script!
          windows.call-overlapped-result
          2
          0
          windows.error-io-incomplete
          -1)
        (windows.test-script! windows.call-wait-object 2 0 0 -1)
        (windows.test-script! windows.call-overlapped-result 3 1 0 3)
        (test.assert-i64-eq
          (io-result-code
            (local_ipc.read-wait!
              (&mut connection)
              (byte_buf.as-mut-bytes (&mut buffer))
              0
              8
              (+ (now) 5000)
              local_ipc.never-canceled
              16))
          3
          "pending read completes")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-read-file)
          1
          "one read issued")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-cancel-io)
          0
          "not canceled")
        (windows.test-reset!)
        (windows.test-script!
          windows.call-write-file
          1
          0
          windows.error-io-pending
          -1)
        (windows.test-script!
          windows.call-overlapped-result
          1
          0
          windows.error-io-incomplete
          -1)
        (windows.test-script!
          windows.call-wait-object
          1
          windows.wait-timeout
          0
          -1)
        (windows.test-script!
          windows.call-overlapped-result
          2
          0
          windows.error-io-incomplete
          -1)
        (windows.test-script! windows.call-cancel-io 1 1 0 -1)
        (windows.test-script! windows.call-wait-object 2 0 0 -1)
        (windows.test-script!
          windows.call-overlapped-result
          3
          0
          windows.error-operation-aborted
          3)
        (let
          [sent
            (local_ipc.write-all!
              (&mut connection)
              (byte_buf.as-bytes (& buffer))
              0
              8
              (+ (now) 5000)
              (lambda () : bool
                (> (windows.test-call-count windows.call-wait-object) 0))
              16)]
          (test.assert-i64-eq
            sent.count
            3
            "cancellation retained committed bytes")
          (test.assert-i64-eq
            (status-code sent.status)
            (error-code kind-canceled 0)
            "canceled while pending")
          (test.assert-i64-eq
            (windows.test-call-count windows.call-write-file)
            1
            "committed bytes were not retried")
          (test.assert-i64-eq
            (windows.test-call-count windows.call-cancel-io)
            1
            "one pending cancellation"))
        (windows.test-reset!)
        (windows.test-script! windows.call-read-file 1 1 0 -1)
        (windows.test-script! windows.call-overlapped-result 1 1 0 9)
        (test.assert-i64-eq
          (io-result-code
            (local_ipc.read-some!
              (&mut connection)
              (byte_buf.as-mut-bytes (&mut buffer))
              0
              8))
          (- 0 (error-code kind-adapter-corrupt 0))
          "count past the request")
        (test.assert-i64-eq
          (io-result-code
            (local_ipc.read-some!
              (&mut connection)
              (byte_buf.as-mut-bytes (&mut buffer))
              0
              8))
          (- 0 (error-code kind-adapter-corrupt 0))
          "poisoned")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-read-file)
          1
          "no host call once poisoned")
        (windows.test-script! windows.call-close-handle 1 1 0 -1)
        (windows.test-script! windows.call-close-handle 2 1 0 -1)
        (test.assert-i64-eq
          (status-code (local_ipc.close! (&mut connection)))
          0
          "closed")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-close-handle)
          2
          "pipe and event closed once")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-virtual-free)
          1
          "storage released")
        (test.assert-i64-eq (busy-slots) 0 "slot free")))))

;; An agent refusal reads only a short response. The tail of the Windows
;; staging area used for the request must already be clear.
(cfg
  (all test (not windows))
  (test
    local-ipc-windows-scrubs-staged-write
    (let
      [_reset : unit (windows.test-reset!)]
      [adapter : local_ipc.LocalIpcAdapter (windows.adapter)]
      [_construction : unit (script-construction!)]
      [token : i64 (direct-connect (& adapter) "\\\\.\\pipe\\agent")]
      [request : byte_buf.ByteBuf
        (byte_buf.from-string "agent secret preimage")]
      [size : i64 request.len]
      (test.assert-true (> token 0) "connected")
      (windows.test-script! windows.call-write-file 1 1 0 -1)
      (windows.test-script! windows.call-overlapped-result 1 1 0 size)
      (test.assert-i64-eq
        (io-step-code (adapter.write-once 0 token request).step)
        size
        "signing request written")
      (windows.test-script! windows.call-read-file 1 1 0 -1)
      (windows.test-script! windows.call-overlapped-result 2 1 0 1)
      (test.assert-i64-eq
        (io-step-code (adapter.read-once 0 token (zero-buffer 1)).step)
        1
        "one-byte reply")
      (let
        [block : i64
          (unsafe
            (windows.slot-get (slots.token-slot token) windows.word-block))]
        [offset : i64 0]
        (while (< offset size)
          (test.assert-i64-eq
            (unsafe
              (cast
                (ptr-read
                  (windows.byte-at block (+ windows.staging-offset offset)))
                : i64))
            0
            "no request bytes in Windows staging")
          (+= offset 1)))
      (windows.test-script! windows.call-close-handle 1 1 0 -1)
      (windows.test-script! windows.call-close-handle 2 1 0 -1)
      (test.assert-i64-eq (status-code (adapter.close 0 token)) 0 "closed"))))

;; A pending read whose completion is larger than the buffer polling it would
;; lose bytes: it is corruption that poisons the slot, and close still releases
;; every handle once.
(cfg
  (all test (not windows))
  (test
    local-ipc-windows-scripted-oversized-completion
    (let
      [_reset : unit (windows.test-reset!)]
      [_construction : unit (script-construction!)]
      [adapter : local_ipc.LocalIpcAdapter (windows.adapter)]
      [token : i64 (direct-connect (& adapter) "\\\\.\\pipe\\agent")]
      [corrupt : i64 (- 0 (error-code kind-adapter-corrupt 0))]
      (test.assert-true (> token 0) "connected")
      (windows.test-reset!)
      (windows.test-script!
        windows.call-read-file
        1
        0
        windows.error-io-pending
        -1)
      (windows.test-script!
        windows.call-overlapped-result
        1
        0
        windows.error-io-incomplete
        -1)
      (windows.test-script! windows.call-wait-object 1 0 0 -1)
      (windows.test-script! windows.call-overlapped-result 2 1 0 5)
      (let
        [issued : local_ipc.LocalIpcIoReply
          (adapter.read-once 0 token (zero-buffer 8))]
        [polled : local_ipc.LocalIpcIoReply
          (adapter.poll-pending 0 token (zero-buffer 2) 10)]
        [again : local_ipc.LocalIpcIoReply
          (adapter.read-once 0 token (zero-buffer 8))]
        (test.assert-i64-eq (io-step-code issued.step) -4 "pending")
        (test.assert-i64-eq (io-step-code polled.step) corrupt "five into two")
        (test.assert-i64-eq (io-step-code again.step) corrupt "poisoned")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-read-file)
          1
          "no host call once poisoned"))
      (windows.test-script! windows.call-close-handle 1 1 0 -1)
      (windows.test-script! windows.call-close-handle 2 1 0 -1)
      (test.assert-i64-eq (status-code (adapter.close 0 token)) 0 "closed")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-cancel-io)
        0
        "nothing pending")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-close-handle)
        2
        "pipe and event closed once")
      (test.assert-i64-eq (busy-slots) 0 "slot free"))))

;; A failed or corrupt pause ends connect with its error, and a pause with no
;; busy name sleeps.
(cfg
  (all test (not windows))
  (test
    local-ipc-windows-scripted-pause
    (let
      [_reset : unit (windows.test-reset!)]
      [endpoint : local_ipc.LocalIpcEndpoint (WindowsPipe "\\\\.\\pipe\\agent")]
      [fresh : local_ipc.LocalIpcAdapter (windows.adapter)]
      (windows.test-script!
        windows.call-create-file
        1
        windows.invalid-handle-value
        windows.error-pipe-busy
        -1)
      (windows.test-script! windows.call-wait-named-pipe 1 0 0 -1)
      (with
        ([connection
            (local_ipc.connect
              (windows.adapter)
              (& endpoint)
              local_ipc.accept-any-peer
              (+ (now) 5000)
              local_ipc.never-canceled
              8)
            local_ipc.cleanup-local-ipc-connection])
        (test.assert-i64-eq
          (connection-code (& connection))
          (error-code kind-adapter-corrupt 0)
          "corrupt pause"))
      (windows.test-reset!)
      (windows.test-script!
        windows.call-create-file
        1
        windows.invalid-handle-value
        windows.error-pipe-busy
        -1)
      (with
        ([connection
            (local_ipc.connect
              (windows.adapter)
              (& endpoint)
              local_ipc.accept-any-peer
              (+ (now) 5000)
              local_ipc.never-canceled
              8)
            local_ipc.cleanup-local-ipc-connection])
        (test.assert-i64-eq
          (connection-code (& connection))
          (error-code kind-unsupported-target 120)
          "failed pause"))
      (windows.test-reset!)
      (test.assert-i64-eq (status-code (fresh.delay 0 5)) 0 "sleep")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-sleep)
        1
        "slept once")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-wait-named-pipe)
        0
        "no busy name")
      (test.assert-i64-eq (busy-slots) 0 "no slot"))))

;; The busy name crosses from a connect to a pause only under ownership of the
;; cell: while another connect owns it the pause sleeps, and `WaitNamedPipeW`
;; only ever sees a private, non-empty copy.
(cfg
  (all test (not windows))
  (test
    local-ipc-windows-busy-cell-ownership
    (let
      [_reset : unit (windows.test-reset!)]
      [storage : (__tl_dyn-array i64)
        (__tl_make-array i64 windows.busy-cell-words)]
      [cell : i64
        (unsafe
          (cast (ptr->int (__tl_array-data storage)) : i64))]
      [name : byte_buf.ByteBuf (text-buffer "\\\\.\\pipe\\agent")]
      [wide : (Array u16 260) (make-array u16 260)]
      [units : i64
        (windows.utf16-encode! (byte_buf.as-bytes (& name)) (&mut wide))]
      (unsafe
        (windows.remember-busy! cell (& wide) units))
      (test.assert-true
        (unsafe
          (windows.busy-claim! cell))
        "claimed by another connect")
      (test.assert-i64-eq
        (status-code
          (unsafe
            (windows.pause cell 5)))
        0
        "pause while owned")
      (unsafe
        (windows.forget-busy! cell))
      (unsafe
        (windows.busy-release! cell))
      (test.assert-i64-eq
        (windows.test-call-count windows.call-sleep)
        1
        "slept instead")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-wait-named-pipe)
        0
        "no name handed over")
      (windows.test-script! windows.call-wait-named-pipe 1 1 0 -1)
      (test.assert-i64-eq
        (status-code
          (unsafe
            (windows.pause cell 5)))
        0
        "pause on the name")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-wait-named-pipe)
        1
        "busy name kept while owned elsewhere")
      (unsafe
        (windows.forget-busy! cell))
      (test.assert-i64-eq
        (status-code
          (unsafe
            (windows.pause cell 5)))
        0
        "forgotten")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-sleep)
        2
        "sleep with no name"))))

;; Close of a pending operation: canceled, then bounded waits. Storage that
;; never completes is kept and the close is corrupt; a completed one is
;; released. A lost handle is never closed.
(cfg
  (all test (not windows))
  (test
    local-ipc-windows-scripted-close
    (let
      [_reset : unit (windows.test-reset!)]
      [adapter : local_ipc.LocalIpcAdapter (windows.adapter)]
      [_script : unit (script-construction!)]
      [token : i64 (direct-connect (& adapter) "\\\\.\\pipe\\agent")]
      (test.assert-true (> token 0) "connected")
      (windows.test-script!
        windows.call-write-file
        1
        0
        windows.error-io-pending
        windows.status-pending)
      (windows.test-script!
        windows.call-overlapped-result
        1
        0
        windows.error-io-incomplete
        -1)
      (let
        [first : local_ipc.LocalIpcIoReply
          (adapter.write-once 0 token (zero-buffer 4))]
        [second : local_ipc.LocalIpcIoReply
          (adapter.write-once 0 token first.buffer)]
        (test.assert-i64-eq (io-step-code first.step) -4 "pending")
        (test.assert-i64-eq
          (io-step-code second.step)
          (- 0 (error-code kind-adapter-corrupt 0))
          "one operation in flight")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-write-file)
          1
          "no second write"))
      (windows.test-script! windows.call-close-handle 1 1 0 -1)
      (test.assert-i64-eq
        (status-code (adapter.close 0 token))
        (error-code kind-adapter-corrupt 0)
        "never completed")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-cancel-io)
        1
        "canceled once")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-wait-object)
        (* 2 windows.close-drain-slices)
        "bounded waits")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-close-handle)
        1
        "pipe closed, event kept")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-virtual-free)
        0
        "storage kept")
      (test.assert-i64-eq
        (status-code (adapter.close 0 token))
        (error-code kind-closed 0)
        "second close")
      (windows.test-reset!)
      (script-construction!)
      (let
        [again : i64 (direct-connect (& adapter) "\\\\.\\pipe\\agent")]
        (test.assert-true (> again 0) "reconnected")
        (windows.test-script!
          windows.call-read-file
          1
          0
          windows.error-io-pending
          -1)
        (windows.test-script!
          windows.call-overlapped-result
          1
          0
          windows.error-io-incomplete
          -1)
        (test.assert-i64-eq
          (io-step-code (adapter.read-once 0 again (zero-buffer 4)).step)
          -4
          "pending read")
        (test.assert-i64-eq
          (io-step-code (adapter.read-once 0 token (zero-buffer 4)).step)
          (- 0 (error-code kind-closed 0))
          "stale token")
        (windows.test-script! windows.call-close-handle 1 1 0 -1)
        (windows.test-script! windows.call-close-handle 2 1 0 -1)
        (test.assert-i64-eq
          (status-code (adapter.close 0 again))
          0
          "completed close")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-cancel-io)
          1
          "canceled")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-close-handle)
          2
          "pipe and event")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-virtual-free)
          1
          "storage released"))
      (windows.test-reset!)
      (script-construction!)
      (let
        [lost : i64 (direct-connect (& adapter) "\\\\.\\pipe\\agent")]
        (windows.test-script!
          windows.call-read-file
          1
          0
          windows.error-invalid-handle
          -1)
        (test.assert-i64-eq
          (io-step-code (adapter.read-once 0 lost (zero-buffer 4)).step)
          (- 0 (error-code kind-adapter-corrupt 6))
          "invalid handle")
        (windows.test-script! windows.call-close-handle 1 1 0 -1)
        (test.assert-i64-eq
          (status-code (adapter.close 0 lost))
          (error-code kind-adapter-corrupt 0)
          "lost")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-close-handle)
          1
          "only the event closed"))
      (test.assert-i64-eq (busy-slots) 0 "slots free"))))

;; Construction failures release what they made exactly once.
(cfg
  (all test (not windows))
  (test
    local-ipc-windows-scripted-construction
    (let
      [_reset : unit (windows.test-reset!)]
      [adapter : local_ipc.LocalIpcAdapter (windows.adapter)]
      (windows.test-script! windows.call-create-file 1 4100 0 -1)
      (windows.test-script!
        windows.call-create-event
        1
        0
        windows.error-not-enough-memory
        -1)
      (test.assert-i64-eq
        (direct-connect (& adapter) "\\\\.\\pipe\\agent")
        (- 0 (error-code kind-resource-exhausted 8))
        "event")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-close-handle)
        1
        "pipe closed")
      (windows.test-reset!)
      (script-construction!)
      (windows.test-script!
        windows.call-virtual-alloc
        1
        0
        windows.error-not-enough-memory
        -1)
      (test.assert-i64-eq
        (direct-connect (& adapter) "\\\\.\\pipe\\agent")
        (- 0 (error-code kind-resource-exhausted 8))
        "allocation")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-close-handle)
        2
        "event and pipe closed")
      (windows.test-reset!)
      (windows.test-script! windows.call-create-file 1 0 0 -1)
      (test.assert-i64-eq
        (direct-connect (& adapter) "\\\\.\\pipe\\agent")
        (- 0 (error-code kind-adapter-corrupt 0))
        "null handle")
      (windows.test-script!
        windows.call-create-file
        2
        windows.invalid-handle-value
        windows.error-access-denied
        -1)
      (test.assert-i64-eq
        (direct-connect (& adapter) "\\\\.\\pipe\\agent")
        (- 0 (error-code kind-permission-denied 5))
        "denied")
      (windows.test-script!
        windows.call-create-file
        3
        windows.invalid-handle-value
        windows.error-file-not-found
        -1)
      (test.assert-i64-eq
        (direct-connect (& adapter) "\\\\.\\pipe\\agent")
        (- 0 (error-code kind-unavailable 2))
        "not found")
      (windows.test-script!
        windows.call-create-file
        4
        windows.invalid-handle-value
        windows.error-pipe-busy
        -1)
      (test.assert-i64-eq
        (direct-connect (& adapter) "\\\\.\\pipe\\agent")
        -1
        "busy retries")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-close-handle)
        0
        "nothing to close")
      (test.assert-i64-eq (busy-slots) 0 "slots free"))))

;; Windows: a test-only named-pipe server in this process.
(cfg
  (all test windows)
  (unsafe
    (extern (fixture-create-pipe
      [name : i64]
      [open-mode : u32]
      [pipe-mode : u32]
      [instances : u32]
      [out-size : u32]
      [in-size : u32]
      [timeout : u32]
      [security : i64]) : i64 (:symbol "CreateNamedPipeW"))))

(cfg
  (all test windows)
  (unsafe
    (extern (fixture-connect-pipe [handle : i64] [overlapped : i64]) : i32 (:symbol "ConnectNamedPipe"))))

(cfg
  (all test windows)
  (unsafe
    (extern (fixture-read
      [handle : i64]
      [data : i64]
      [count : u32]
      [done : i64]
      [overlapped : i64]) : i32 (:symbol "ReadFile"))))

(cfg
  (all test windows)
  (unsafe
    (extern (fixture-write
      [handle : i64]
      [data : i64]
      [count : u32]
      [done : i64]
      [overlapped : i64]) : i32 (:symbol "WriteFile"))))

(cfg
  (all test windows)
  (unsafe
    (extern (fixture-close [handle : i64]) : i32 (:symbol "CloseHandle"))))

(cfg
  (all test windows)
  (extern (fixture-process-id) : u32 (:symbol "GetCurrentProcessId")))

(cfg
  (all test windows)
  (unsafe
    (extern (fixture-session-id [process : u32] [session : i64]) : i32 (:symbol "ProcessIdToSessionId"))))

(cfg
  (all test windows)
  (extern (fixture-last-error) : u32 (:symbol "GetLastError")))

;; A per-process pipe name for one case.
(cfg
  (all test windows)
  (define (pipe-name [tag : (& tag str)]) : String
    (str_cat.str-cat
      "\\\\.\\pipe\\tl-local-ipc-"
      (string.int->string (cast (fixture-process-id) : i64))
      "-"
      (string.copy tag))))

;; One synchronous byte-mode server instance of `name` (at most `instances`)
;; that rejects remote clients.
(cfg
  (all test windows)
  (define (server-create [name : (& name str)] [instances : i64]) : i64
    (let
      [wide : (Array u16 260) (make-array u16 260)]
      [units : i64
        (windows.utf16-encode! (byte_buf.str-as-bytes name) (&mut wide))]
      [handle : i64
        (unsafe
          (fixture-create-pipe
            (cast (ptr->int (ptr-addr-of wide)) : i64)
            (cast 3 : u32)
            (cast 8 : u32)
            (cast instances : u32)
            (cast 65536 : u32)
            (cast 65536 : u32)
            (cast 0 : u32)
            0))]
      (test.assert-true (> units 0) "fixture name")
      (test.assert-true (> handle 0) "fixture pipe")
      handle)))

;; Complete the server side of a client connection already made.
(cfg
  (all test windows)
  (define (server-accept [server : i64]) : unit
    (let
      [ok : i32
        (unsafe
          (fixture-connect-pipe server 0))]
      [error : i64 (cast (fixture-last-error) : i64)]
      (test.assert-true (or (not (= ok 0)) (= error 535)) "fixture accept"))))

(cfg
  (all test windows)
  (define (server-close [server : i64]) : unit
    (test.assert-true
      (not
        (=
          (unsafe
            (fixture-close server))
          0))
      "fixture close")))

;; Write `count` bytes 1, 2, 3, ... (mod 251) from the server side.
(cfg
  (all test windows)
  (define (server-send [server : i64] [count : i64]) : unit
    (let
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 count)]
      [done : (Array u32 2) (make-array u32 2)]
      [index : i64 0]
      (while (< index count)
        (set! (array-ref bytes index) (cast (+ (% index 251) 1) : u8))
        (set! index (+ index 1)))
      (test.assert-true
        (not
          (=
            (unsafe
              (fixture-write
                server
                (cast (ptr->int (__tl_array-data bytes)) : i64)
                (cast count : u32)
                (cast (ptr->int (ptr-addr-of done)) : i64)
                0))
            0))
        "fixture write")
      (test.assert-i64-eq
        (cast (array-ref done 0) : i64)
        count
        "fixture wrote all"))))

;; Read exactly `count` bytes on the server side and return their sum.
(cfg
  (all test windows)
  (define (server-receive-sum [server : i64] [count : i64]) : i64
    (let
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 count)]
      [done : (Array u32 2) (make-array u32 2)]
      [got : i64 0]
      [sum : i64 0]
      [index : i64 0]
      (while (< got count)
        (test.assert-true
          (not
            (=
              (unsafe
                (fixture-read
                  server
                  (+ (cast (ptr->int (__tl_array-data bytes)) : i64) got)
                  (cast (- count got) : u32)
                  (cast (ptr->int (ptr-addr-of done)) : i64)
                  0))
              0))
          "fixture read")
        (set! got (+ got (cast (array-ref done 0) : i64))))
      (while (< index count)
        (set! sum (+ sum (cast (array-ref bytes index) : i64)))
        (set! index (+ index 1)))
      sum)))

;; Sum of bytes 1, 2, 3, ... (mod 251) as `server-send` writes them.
(define (pattern-sum [count : i64]) : i64
  (let
    [index : i64 0]
    [sum : i64 0]
    (while (< index count)
      (set! sum (+ sum (+ (% index 251) 1)))
      (set! index (+ index 1)))
    sum))

(cfg
  (all test windows)
  (define (open [name : (& name str)] [deadline-ms : i64]) : local_ipc.LocalIpcConnection
    (let
      [endpoint : local_ipc.LocalIpcEndpoint (WindowsPipe (string.copy name))]
      (local_ipc.connect
        (windows.adapter)
        (& endpoint)
        local_ipc.accept-any-peer
        deadline-ms
        local_ipc.never-canceled
        64))))

;; Connect with real peer facts, every split point both ways, writes and reads
;; across `transfer-max`, tail bytes before EOF, a write after peer close, and
;; exactly one close of each handle.
(cfg
  (all test windows)
  (test
    local-ipc-windows-connect-and-transfer
    (let
      [_reset : unit (windows.test-reset!)]
      [name : String (pipe-name "transfer")]
      [server : i64 (server-create (& name) 1)]
      [buffer : byte_buf.ByteBuf (zero-buffer 20000)]
      [payload : byte_buf.ByteBuf (zero-buffer 20000)]
      (with
        ([connection
            (open (& name) (+ (now) 5000))
            local_ipc.cleanup-local-ipc-connection])
        (test.assert-i64-eq (connection-code (& connection)) 0 "connected")
        (server-accept server)
        (let
          [peer : local_ipc.LocalIpcPeer
            (local_ipc.connection-peer (& connection))]
          [session : (Array u32 2) (make-array u32 2)]
          (test.assert-true
            (not
              (=
                (unsafe
                  (fixture-session-id
                    (fixture-process-id)
                    (cast (ptr->int (ptr-addr-of session)) : i64)))
                0))
            "own session")
          (test.assert-i64-eq
            peer.process-id
            (cast (fixture-process-id) : i64)
            "server pid")
          (test.assert-i64-eq
            peer.session-id
            (cast (array-ref session 0) : i64)
            "server session")
          (test.assert-i64-eq peer.user-id -1 "no uid"))
        (let
          [split : i64 1]
          (while (< split 10)
            (server-send server 10)
            (let
              [first : local_ipc.LocalIpcTransfer
                (local_ipc.read-exact!
                  (&mut connection)
                  (byte_buf.as-mut-bytes (&mut buffer))
                  0
                  split
                  (+ (now) 2000)
                  local_ipc.never-canceled
                  16)]
              [rest : local_ipc.LocalIpcTransfer
                (local_ipc.read-exact!
                  (&mut connection)
                  (byte_buf.as-mut-bytes (&mut buffer))
                  split
                  (- 10 split)
                  (+ (now) 2000)
                  local_ipc.never-canceled
                  16)]
              (test.assert-i64-eq (+ first.count rest.count) 10 "read split")
              (test.assert-i64-eq
                (cast (byte_buf.ref (& buffer) 9) : i64)
                10
                "bytes landed"))
            (set! payload (byte_buf.set! payload 0 (cast split : u8)))
            (let
              [first : local_ipc.LocalIpcTransfer
                (local_ipc.write-all!
                  (&mut connection)
                  (byte_buf.as-bytes (& payload))
                  0
                  split
                  (+ (now) 2000)
                  local_ipc.never-canceled
                  16)]
              [rest : local_ipc.LocalIpcTransfer
                (local_ipc.write-all!
                  (&mut connection)
                  (byte_buf.as-bytes (& payload))
                  split
                  (- 10 split)
                  (+ (now) 2000)
                  local_ipc.never-canceled
                  16)]
              (test.assert-i64-eq (+ first.count rest.count) 10 "write split")
              (test.assert-i64-eq
                (server-receive-sum server 10)
                split
                "server got bytes"))
            (set! split (+ split 1))))
        (server-send server 20000)
        (let
          [big : local_ipc.LocalIpcTransfer
            (local_ipc.read-exact!
              (&mut connection)
              (byte_buf.as-mut-bytes (&mut buffer))
              0
              20000
              (+ (now) 5000)
              local_ipc.never-canceled
              64)]
          (test.assert-i64-eq big.count 20000 "read across transfer-max")
          (test.assert-i64-eq (status-code big.status) 0 "read status"))
        (let
          [big : local_ipc.LocalIpcTransfer
            (local_ipc.write-all!
              (&mut connection)
              (byte_buf.as-bytes (& buffer))
              0
              20000
              (+ (now) 5000)
              local_ipc.never-canceled
              64)]
          (test.assert-i64-eq big.count 20000 "write across transfer-max")
          (test.assert-i64-eq
            (server-receive-sum server 20000)
            (pattern-sum 20000)
            "server got all"))
        (server-send server 3)
        (server-close server)
        (let
          [tail : local_ipc.LocalIpcTransfer
            (local_ipc.read-exact!
              (&mut connection)
              (byte_buf.as-mut-bytes (&mut buffer))
              0
              8
              (+ (now) 2000)
              local_ipc.never-canceled
              16)]
          (test.assert-i64-eq tail.count 3 "tail before EOF")
          (test.assert-i64-eq
            (status-code tail.status)
            (error-code kind-peer-closed 0)
            "EOF after tail"))
        (let
          [sent : local_ipc.LocalIpcTransfer
            (local_ipc.write-all!
              (&mut connection)
              (byte_buf.as-bytes (& payload))
              0
              4
              (+ (now) 2000)
              local_ipc.never-canceled
              16)]
          (test.assert-i64-eq sent.count 0 "nothing written")
          (match sent.status
            [(Ok) (test.assert-true false "write after peer close")]
            [(Err failure)
              (test.assert-i64-eq
                (local_ipc.error-kind-code failure.kind)
                kind-peer-closed
                "peer closed")]))
        (test.assert-i64-eq
          (status-code (local_ipc.close! (&mut connection)))
          0
          "closed")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-close-handle)
          2
          "pipe and event closed once")
        (test.assert-i64-eq
          (windows.test-call-count windows.call-virtual-free)
          1
          "storage released"))
      (test.assert-i64-eq (busy-slots) 0 "slot free"))))

;; A read that times out is canceled and drained before it returns; the pipe
;; stays usable and no stale operation takes later bytes. A primitive read
;; with nothing waiting completes canceled.
(cfg
  (all test windows)
  (test
    local-ipc-windows-timeout-cancel
    (let
      [_reset : unit (windows.test-reset!)]
      [name : String (pipe-name "timeout")]
      [server : i64 (server-create (& name) 1)]
      [buffer : byte_buf.ByteBuf (zero-buffer 8)]
      (with
        ([connection
            (open (& name) (+ (now) 5000))
            local_ipc.cleanup-local-ipc-connection])
        (test.assert-i64-eq (connection-code (& connection)) 0 "connected")
        (server-accept server)
        (let
          [started : i64 (now)]
          [result : local_ipc.LocalIpcIoResult
            (local_ipc.read-wait!
              (&mut connection)
              (byte_buf.as-mut-bytes (&mut buffer))
              0
              8
              (+ (now) 250)
              local_ipc.never-canceled
              64)]
          (test.assert-i64-eq
            (io-result-code result)
            (- 0 (error-code kind-timed-out 0))
            "timed out")
          (test.assert-true (>= (- (now) started) 200) "waited to the deadline")
          (test.assert-true
            (>= (windows.test-call-count windows.call-cancel-io) 1)
            "canceled"))
        (test.assert-i64-eq
          (io-result-code
            (local_ipc.read-some!
              (&mut connection)
              (byte_buf.as-mut-bytes (&mut buffer))
              0
              8))
          (- 0 (error-code kind-canceled 995))
          "primitive read without data")
        (server-send server 2)
        (test.assert-i64-eq
          (io-result-code
            (local_ipc.read-wait!
              (&mut connection)
              (byte_buf.as-mut-bytes (&mut buffer))
              0
              8
              (+ (now) 2000)
              local_ipc.never-canceled
              64))
          2
          "later bytes")
        (test.assert-i64-eq
          (+
            (cast (byte_buf.ref (& buffer) 0) : i64)
            (cast (byte_buf.ref (& buffer) 1) : i64))
          3
          "in order")
        (test.assert-i64-eq
          (status-code (local_ipc.close! (&mut connection)))
          0
          "closed"))
      (server-close server)
      (test.assert-i64-eq (busy-slots) 0 "slot free"))))

;; A busy single instance waits in bounded `WaitNamedPipeW` slices to the
;; deadline; a missing pipe is unavailable; one busy attempt followed by a
;; free instance connects after one pause.
(cfg
  (all test windows)
  (test
    local-ipc-windows-busy-instance
    (let
      [_reset : unit (windows.test-reset!)]
      [name : String (pipe-name "busy")]
      [server : i64 (server-create (& name) 1)]
      (with
        ([first
            (open (& name) (+ (now) 5000))
            local_ipc.cleanup-local-ipc-connection])
        (test.assert-i64-eq (connection-code (& first)) 0 "first")
        (server-accept server)
        (let
          [started : i64 (now)]
          (with
            ([second
                (open (& name) (+ (now) 300))
                local_ipc.cleanup-local-ipc-connection])
            (test.assert-i64-eq
              (connection-code (& second))
              (error-code kind-timed-out 0)
              "busy until the deadline")
            (test.assert-true
              (>= (- (now) started) 250)
              "paused to the deadline")
            (test.assert-true
              (>= (windows.test-call-count windows.call-wait-named-pipe) 2)
              "bounded slices")
            (test.assert-i64-eq
              (windows.test-call-count windows.call-sleep)
              0
              "no plain sleep"))))
      (server-close server)
      (let
        [missing : String (pipe-name "missing")]
        (with
          ([connection
              (open (& missing) (+ (now) 2000))
              local_ipc.cleanup-local-ipc-connection])
          (test.assert-i64-eq
            (connection-code (& connection))
            (error-code kind-unavailable 2)
            "missing pipe")))
      (windows.test-reset!)
      (let
        [again : i64 (server-create (& name) 1)]
        (windows.test-script!
          windows.call-create-file
          1
          windows.invalid-handle-value
          windows.error-pipe-busy
          -1)
        (with
          ([connection
              (open (& name) (+ (now) 5000))
              local_ipc.cleanup-local-ipc-connection])
          (test.assert-i64-eq
            (connection-code (& connection))
            0
            "connected after a pause")
          (test.assert-i64-eq
            (windows.test-call-count windows.call-wait-named-pipe)
            1
            "one pause")
          (test.assert-i64-eq
            (windows.test-call-count windows.call-create-file)
            2
            "two attempts"))
        (server-close again))
      (test.assert-i64-eq (busy-slots) 0 "slots free"))))

;; A completion count past the request poisons the slot, which still closes
;; once; a closed token stays stale when its slot is reused.
(cfg
  (all test windows)
  (test
    local-ipc-windows-corruption-and-reuse
    (let
      [_reset : unit (windows.test-reset!)]
      [name : String (pipe-name "reuse")]
      [server : i64 (server-create (& name) 2)]
      [adapter : local_ipc.LocalIpcAdapter (windows.adapter)]
      [token : i64 (direct-connect (& adapter) (& name))]
      ;; The second instance exists only after the first is accepted, so the
      ;; synchronous accept cannot wait on an instance the client missed.
      [_accepted : unit (server-accept server)]
      [spare : i64 (server-create (& name) 2)]
      (test.assert-true (> token 0) "connected")
      (server-send server 4)
      (windows.test-script! windows.call-overlapped-result 1 1 0 5000)
      (test.assert-i64-eq
        (io-step-code (adapter.read-once 0 token (zero-buffer 8)).step)
        (- 0 (error-code kind-adapter-corrupt 0))
        "count past the request")
      (test.assert-i64-eq
        (io-step-code (adapter.read-once 0 token (zero-buffer 8)).step)
        (- 0 (error-code kind-adapter-corrupt 0))
        "poisoned")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-read-file)
        1
        "no read once poisoned")
      (test.assert-i64-eq (status-code (adapter.close 0 token)) 0 "closed")
      (test.assert-i64-eq
        (windows.test-call-count windows.call-close-handle)
        2
        "pipe and event closed once")
      (let
        [next : i64 (direct-connect (& adapter) (& name))]
        (test.assert-true (> next 0) "reconnected")
        (test.assert-false (= next token) "fresh token")
        (test.assert-i64-eq
          (io-step-code (adapter.read-once 0 token (zero-buffer 8)).step)
          (- 0 (error-code kind-closed 0))
          "stale token")
        (test.assert-i64-eq
          (status-code (adapter.close 0 token))
          (error-code kind-closed 0)
          "stale close")
        (test.assert-i64-eq (status-code (adapter.close 0 next)) 0 "closed"))
      (server-close server)
      (server-close spare)
      (test.assert-i64-eq (busy-slots) 0 "slots free"))))