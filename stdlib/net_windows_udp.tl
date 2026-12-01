;# Windows x64 UDP capability for stdlib.net. Socket handles never cross dispatch.
(import stdlib.net)
(import stdlib.byte_buf as buf)
(cfg windows (import stdlib.arena))
(cfg windows (import stdlib.net_windows_winsock as ws))
(import stdlib.net_windows_socket as core)
(import stdlib.time)
(cfg test (import stdlib.test))

(cfg
  windows
  (unsafe
    (extern (handle-information [socket : u64] [flags : (MutPtr u32)]) : i32 (:symbol "GetHandleInformation"))))

;: Monotonic clock callback for shared deadlines.
(define (now-ms [_context : i64]) : i64
  (match (time.monotonic-ms)
    [(OkTimeMs ms) ms]
    [_ -1]))

;: Pass this capability to net.udp-bind on Windows x64.
(define (adapter) : net.NetAdapter
  (net.NetAdapter 0 now-ms dispatch))

;: Check the original cancellation probe, deadline and remaining setup budget.
(define (setup-limit [req : net.NetRequest] [calls : i64]) : net.NetStatus
  (net.stop-reason (adapter) req.limits (- req.limits.work calls)))

;: On failure the caller still owns the fresh lease and the socket.
(cfg
  windows
  (unsafe
    (define (configure
      [table : ws.WinsockTable]
      [socket : u64]
      [req : net.NetRequest]
      [duplicate? : bool]
      [calls : (&mut i64)]) : net.NetStatus
      (try (setup-limit req (deref calls)))
      (let
        [flags : u32 0]
        (set! (deref calls) (+ (deref calls) 1))
        (when
          (=
            (unsafe
              (handle-information socket (ptr-addr-of flags)))
            0)
          (let
            [code : u32 (ws.winsock-get-last-error)]
            (return
              (net.Err
                (net.NetError
                  (net.Unavailable)
                  (net.WindowsKernel)
                  (cast code : i64))))))
        (when
          (!= (bit-and flags 1) 0)
          (return (net.Err (net.error (net.Unavailable))))))
      (try (setup-limit req (deref calls)))
      (let
        [one : u32 1]
        (set! (deref calls) (+ (deref calls) 1))
        (when
          (!=
            (unsafe
              (table.ioctl socket (cast 2147772030 : i32) (ptr-addr-of one)))
            0)
          (let
            [code : i32
              (unsafe
                (table.last-error))]
            (return
              (net.Err
                (net.NetError
                  (net.Unavailable)
                  (net.WindowsWsa)
                  (cast (cast code : u32) : i64))))))
        (when duplicate? (return (net.Ok)))
        (let
          [family : i64 (net.address-family req.address)]
          [name : core.Name (core.encode req.address)]
          (when
            (= family 6)
            (try (setup-limit req (deref calls)))
            (set! (deref calls) (+ (deref calls) 1))
            (when
              (!=
                (unsafe
                  (table.set-option
                    socket
                    41
                    27
                    (ptr-cast (ptr-addr-of one) : (Ptr u8))
                    4))
                0)
              (return
                (net.Err
                  (core.wsa-error
                    (unsafe
                      (table.last-error)))))))
          (try (setup-limit req (deref calls)))
          (set! (deref calls) (+ (deref calls) 1))
          (if (=
            (unsafe
              (table.bind
                socket
                (ptr-cast (ptr-addr-of name) : (Ptr ws.WinsockSockAddr))
                (core.name-size family)))
            0)
            (net.Ok)
            (net.Err
              (core.wsa-error
                (unsafe
                  (table.last-error))))))))))

;: Unpublished pointer-width handle, or the operation error captured before cleanup.
(cfg
  windows
  (defenum NewSocket
    (Opened u64)
    (OpenError net.NetError)))

(cfg
  windows
  (unsafe
    (define (open-native
      [table : ws.WinsockTable]
      [lease : (& ws.WinsockLease)]
      [req : net.NetRequest]
      [family : (&mut i64)]
      [calls : (&mut i64)]) : NewSocket
      (let
        [dup? : bool
          (match req.operation
            [(Duplicate) true]
            [_ false])]
        [info : ws.WinsockProtocolInfoW
          (ws.WinsockProtocolInfoW (make-array u32 157))]
        [p : (MutPtr ws.WinsockProtocolInfoW)
          (ptr-null : (MutPtr ws.WinsockProtocolInfoW))]
        (match (setup-limit req (deref calls))
          [(Err e) (return (OpenError e))]
          [_ unit])
        (when
          dup?
          ;; Reserve the socket call before minting the one-use record. If the
          ;; probe stops us afterward, redeem and close it as mandatory cleanup.
          (when
            (< (- req.limits.work (deref calls)) 3)
            (return (OpenError (net.error (net.WorkExhausted)))))
          (let
            [pid : u32 (ws.winsock-current-process-id)]
            (set! (deref calls) (+ 1 (deref calls)))
            (match (setup-limit req (deref calls))
              [(Err e) (return (OpenError e))]
              [_ unit])
            (set!
              p
              (unsafe
                (ptr-addr-of info)))
            (set! (deref calls) (+ 1 (deref calls)))
            (match (unsafe
              (core.duplicate-info req.token pid p family))
              [(Err e) (return (OpenError e))]
              [_ unit])))
        (let
          [stop : net.NetStatus
            (if dup?
              (setup-limit req (deref calls))
              (net.Ok))]
          [af : i32
            (if (= (deref family) 4)
              2
              23)]
          (set! (deref calls) (+ 1 (deref calls)))
          (match (unsafe
            (ws.winsock-create-socket-with-lease
              lease
              (if dup?
                -1
                af)
              (if dup?
                -1
                2)
              (if dup?
                -1
                17)
              p
              0
              129))
            [(WinsockSocketErr e)
              (OpenError
                (match stop
                  [(Err stopped) stopped]
                  [_ (net.step-error (core.create-error e))]))]
            [(WinsockSocketOk socket)
              (match stop
                [(Err e)
                  (unsafe
                    (table.close socket))
                  (OpenError e)]
                [(Ok)
                  ;; Validate provider output after redeeming it, so even malformed
                  ;; metadata cannot strand a one-use protocol record.
                  (if (and
                    dup?
                    (or
                      (!= (array-ref info.words 19) (cast af : u32))
                      (!= (array-ref info.words 22) 2)
                      (!= (array-ref info.words 23) 17)))
                    (begin
                      (unsafe
                        (table.close socket))
                      (OpenError (net.error (net.AdapterCorrupt))))
                    (Opened socket))])]))))))

(cfg
  windows
  (unsafe
    (define (create [req : net.NetRequest] [calls : (&mut i64)]) : net.NetStep
      (let
        [home : i64 (arena.tl_arena_make_small)]
        [family : i64 (net.address-family req.address)]
        [dup? : bool
          (match req.operation
            [(Duplicate) true]
            [_ false])]
        (set! (deref calls) (+ (deref calls) 1))
        (let
          [step : net.NetStep
            (match (unsafe
              (core.acquire-in home))
              [(WinsockAcquireErr e) (core.create-error e)]
              [(WinsockAcquired lease)
                (match (unsafe
                  (ws.winsock-table-for-lease (& lease)))
                  [(WinsockTableErr e)
                    (ws.cleanup-winsock-lease lease)
                    (core.create-error e)]
                  [(WinsockTableOk table)
                    (match (unsafe
                      (open-native table (& lease) req (&mut family) calls))
                      [(OpenError e)
                        (ws.cleanup-winsock-lease lease)
                        (net.Failed e)]
                      [(Opened socket)
                        (match (unsafe
                          (configure table socket req dup? calls))
                          [(Err e)
                            (unsafe
                              (table.close socket))
                            (ws.cleanup-winsock-lease lease)
                            (net.Failed e)]
                          [(Ok)
                            (unsafe
                              (core.publish socket family lease home table))])])])])]
          (match step
            [(Created _) unit]
            [_
              (unsafe
                (core.retire home))])
          step)))))

(cfg
  windows
  (unsafe
    (define (socket-name
      [table : ws.WinsockTable]
      [socket : u64]
      [family : i64]
      [req : net.NetRequest]) : net.NetStep
      (let
        [name : core.Name (core.blank-name)]
        [size : i32 28]
        [p : (MutPtr ws.WinsockSockAddr)
          (unsafe
            (ptr-cast (ptr-addr-of name) : (MutPtr ws.WinsockSockAddr)))]
        [preflight? : bool
          (match req.operation
            [(Preflight) true]
            [_ false])]
        [rc : i32
          (unsafe
            (match req.operation
              [(LocalAddress) (table.local-name socket p (ptr-addr-of size))]
              [_ (table.peer-name socket p (ptr-addr-of size))]))]
        (if (= rc -1)
          (let
            [code : i32
              (unsafe
                (table.last-error))]
            (if (and preflight? (= req.value 0) (= code 10057))
              (net.Complete)
              (core.failed code)))
          (if (!= rc 0)
            (core.corrupt)
            (match (core.decode name size family)
              [(Address endpoint)
                (if preflight?
                  (if (= req.value 1)
                    (net.Complete)
                    (net.Failed (net.error (net.AlreadyConnected))))
                  (net.Endpoint endpoint))]
              [(AddressError e) (net.Failed e)])))))))

;: Translate one receive return, including Winsock's committed WSAEMSGSIZE.
(define (received
  [rc : i32]
  [code : i32]
  [capacity : i64]
  [from? : bool]
  [name : core.Name]
  [size : i32]
  [family : i64]) : net.NetStep
  (let
    [truncated? : bool (and (= rc -1) (= code 10040))]
    [count : i64
      (if truncated?
        capacity
        (cast rc : i64))]
    (cond
      [(and (= rc -1) (not truncated?)) (core.failed code)]
      [(or (< count 0) (> count capacity)) (core.corrupt)]
      [(not from?) (net.Data count truncated?)]
      [else
        (match (core.decode name size family)
          [(Address peer) (net.DatagramFrom count truncated? peer)]
          [_ (net.MetadataFailure count truncated?)])])))

;: Return the exact committed count, including short and zero-byte sends.
(define (sent [rc : i32] [code : i32] [requested : i32]) : net.NetStep
  (cond
    [(= rc -1) (core.failed code)]
    [(or (< rc 0) (> rc requested)) (core.corrupt)]
    [else (net.Data (cast rc : i64) false)]))

(cfg
  windows
  (unsafe
    (define (transfer
      [table : ws.WinsockTable]
      [socket : u64]
      [family : i64]
      [req : net.NetRequest]
      [buffer : (&mut buf.ByteBuf)]) : net.NetStep
      (when
        (or
          (< buffer.len 0)
          (> buffer.len 65507)
          (> buffer.len (array-length buffer.slots)))
        (return (net.Failed (net.error (net.InvalidRange)))))
      (let
        [dummy : u8 0]
        [n : i32 (cast buffer.len : i32)]
        [p : (MutPtr u8)
          (unsafe
            (if (= n 0)
              (ptr-addr-of dummy)
              (__tl_array-data buffer.slots)))]
        [writing? : bool (not (net.reading? req.operation))]
        (if writing?
          (let
            [rc : i32
              (match req.operation
                [(SendTo)
                  (when
                    (!= (net.address-family req.address) family)
                    (return
                      (net.Failed (net.error (net.UnsupportedAddressFamily)))))
                  (let
                    [name : core.Name (core.encode req.address)]
                    (unsafe
                      (table.send-to
                        socket
                        (ptr-cast p : (Ptr u8))
                        n
                        0
                        (ptr-cast (ptr-addr-of name) : (Ptr ws.WinsockSockAddr))
                        (core.name-size family))))]
                [_
                  (unsafe
                    (table.send socket (ptr-cast p : (Ptr u8)) n 0))])]
            (sent
              rc
              (if (= rc -1)
                (unsafe
                  (table.last-error))
                0)
              n))
          (let
            [from? : bool
              (match req.operation
                [(ReceiveFrom) true]
                [(PeekFrom) true]
                [_ false])]
            [flags : i32
              (match req.operation
                [(PeekFrom) 2]
                [(PeekDatagram) 2]
                [_ 0])]
            [name : core.Name (core.blank-name)]
            [size : i32 28]
            [rc : i32
              (unsafe
                (if from?
                  (table.receive-from
                    socket
                    p
                    n
                    flags
                    (ptr-cast (ptr-addr-of name) : (MutPtr ws.WinsockSockAddr))
                    (ptr-addr-of size))
                  (table.receive socket p n flags)))]
            [code : i32
              (if (= rc -1)
                (unsafe
                  (table.last-error))
                0)]
            (received rc code buffer.len from? name size family)))))))

;: Native getters produce a four-byte BOOL, hop count or consuming SO_ERROR.
(define (option-value [option : net.SocketOption] [value : i32] [size : i32]) : net.NetStep
  (when (!= size 4) (return (core.corrupt)))
  (match option
    [(TakeError)
      (if (= value 0)
        (net.Complete)
        (net.PendingError (core.wsa-error value)))]
    [(Broadcast)
      (net.OptionValue
        (if (= value 0)
          0
          1))]
    [(UnicastHopLimit)
      (if (and (>= value 1) (<= value 255))
        (net.OptionValue (cast value : i64))
        (core.corrupt))]
    [_ (core.corrupt)]))

(cfg
  windows
  (unsafe
    (define (option
      [table : ws.WinsockTable]
      [socket : u64]
      [family : i64]
      [req : net.NetRequest]) : net.NetStep
      (let
        [set? : bool
          (match req.operation
            [(SetOption) true]
            [_ false])]
        [level : i32
          (match req.option
            [(UnicastHopLimit)
              (if (= family 4)
                0
                41)]
            [_ 65535])]
        [key : i32
          (match req.option
            [(UnicastHopLimit) 4]
            [(Broadcast) 32]
            [_ 4103])]
        [value : i32 (cast req.value : i32)]
        [size : i32 4]
        (match (net.option-valid req.kind family req.option req.value set?)
          [(Err e) (return (net.Failed e))]
          [_ unit])
        (let
          [rc : i32
            (unsafe
              (if set?
                (table.set-option
                  socket
                  level
                  key
                  (ptr-cast (ptr-addr-of value) : (Ptr u8))
                  4)
                (table.get-option
                  socket
                  level
                  key
                  (ptr-cast (ptr-addr-of value) : (MutPtr u8))
                  (ptr-addr-of size))))]
          (cond
            [(!= rc 0)
              (unsafe
                (core.status table rc))]
            [set? (net.Complete)]
            [else (option-value req.option value size)]))))))

(cfg
  windows
  (unsafe
    (define (operate
      [socket : u64]
      [family : i64]
      [table : ws.WinsockTable]
      [req : net.NetRequest]
      [buffer : (&mut buf.ByteBuf)]) : net.NetStep
      (match req.operation
        [(LocalAddress)
          (unsafe
            (socket-name table socket family req))]
        [(PeerAddress)
          (unsafe
            (socket-name table socket family req))]
        [(Preflight)
          (unsafe
            (socket-name table socket family req))]
        [(WaitRead)
          (unsafe
            (core.wait-one table socket true req.value))]
        [(WaitWrite)
          (unsafe
            (core.wait-one table socket false req.value))]
        [(ConnectDatagram)
          (when
            (!= family (net.address-family req.address))
            (return (net.Failed (net.error (net.UnsupportedAddressFamily)))))
          (let
            [name : core.Name (core.encode req.address)]
            (unsafe
              (core.status
                table
                (table.connect
                  socket
                  (ptr-cast (ptr-addr-of name) : (Ptr ws.WinsockSockAddr))
                  (core.name-size family)))))]
        [(GetOption)
          (unsafe
            (option table socket family req))]
        [(SetOption)
          (unsafe
            (option table socket family req))]
        [(or (Send) (Receive) (PeekDatagram) (SendTo) (ReceiveFrom) (PeekFrom))
          (unsafe
            (transfer table socket family req buffer))]
        [_ (net.Failed (net.error (net.UnsupportedCapability)))]))))

(cfg
  windows
  (unsafe
    (define (dispatch-step
      [req : net.NetRequest]
      [buffer : (&mut buf.ByteBuf)]
      [calls : (&mut i64)]) : net.NetStep
      (when
        (!= (net.kind-code req.kind) 3)
        (return (net.Failed (net.error (net.UnsupportedCapability)))))
      (when
        (not (net.status-ok? (net.validate-address req.address)))
        (return (net.Failed (net.error (net.InvalidEndpoint)))))
      (when
        (not (net.limits-valid? req.limits))
        (return (net.Failed (net.error (net.InvalidRange)))))
      (match req.operation
        [(Close) unit]
        [_
          (match (setup-limit req 0)
            [(Err e) (return (net.Failed e))]
            [_ unit])])
      (match req.operation
        [(Create)
          (when (!= req.token -1) (return (core.corrupt)))
          (return
            (unsafe
              (create req calls)))]
        [(Duplicate)
          (match (unsafe
            (core.lock-token req.token false))
            [(LookupError e) (return (net.Failed e))]
            [(Locked p)
              (unsafe
                (core.unlock p))])
          (return
            (unsafe
              (create req calls)))]
        [_ unit])
      (let
        [closing? : bool
          (match req.operation
            [(Close) true]
            [_ false])]
        (match (unsafe
          (core.lock-owner req.token closing?))
          [(OwnerError e) (net.Failed e)]
          [(Owner owner)
            (set! (deref calls) 1)
            (let
              [step : net.NetStep
                (if closing?
                  (unsafe
                    (core.close-locked owner))
                  (unsafe
                    (operate owner.socket owner.family owner.table req buffer)))]
              (unsafe
                (core.unlock owner.slot))
              step)])))))

;: Validate capability context and hand back the original transfer storage.
(define (dispatch
  [context : i64]
  [_req : net.NetRequest]
  [buffer : buf.ByteBuf]) : net.NetReply
  (let
    [calls : i64 0]
    [step : net.NetStep
      (if (!= context 0)
        (core.corrupt)
        (cfg
          windows
          (unsafe
            (dispatch-step _req (&mut buffer) (&mut calls)))
          (net.Failed (net.error (net.UnsupportedTarget)))))]
    (net.NetReply step buffer calls)))

;: Exercise each construction rollback boundary with a real startup ledger.
(cfg
  (all test windows)
  (define (test-setup-leases) : unit
    (begin
      ;; Warm publication so only per-owner startups enter the counters.
      (match (ws.winsock-acquire)
        [(WinsockAcquired lease) (ws.cleanup-winsock-lease lease)]
        [_ (test.assert-true false "Winsock startup")])
      (ws.winsock-test-reset-counters!)
      (let
        [work : i64 1]
        (while (< work 5)
          (match (net.udp-bind
            (adapter)
            (net.empty-address)
            (net.NetLimits (net.NoDeadline) net.never-canceled work))
            [(UdpError e)
              (match e.kind
                [(WorkExhausted) unit]
                [_ (test.assert-true false "setup error")])]
            [(UdpOk socket)
              (net.cleanup-udp-socket socket)
              (test.assert-true false "unexpected socket")])
          (test.assert-true
            (ws.winsock-test-counters-match? 0 0 0 work work)
            "rollback lease balance")
          (+= work 1)))
      (match (net.udp-bind (adapter) (net.empty-address) (net.default-limits))
        [(UdpError _) (test.assert-true false "UDP owner")]
        [(UdpOk owner)
          (with
            ([socket owner net.cleanup-udp-socket])
            (match (net.udp-duplicate! (&mut socket))
              [(UdpError _) (test.assert-true false "UDP duplicate")]
              [(UdpOk copy) (net.cleanup-udp-socket copy)])
            (test.assert-true
              (ws.winsock-test-counters-match? 0 0 0 6 5)
              "source remains live"))])
      (test.assert-true
        (ws.winsock-test-counters-match? 0 0 0 6 6)
        "last owner close"))))

(test windows-udp-setup-leases (cfg windows (test-setup-leases) unit))