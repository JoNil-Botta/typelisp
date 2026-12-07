;# Checked socket setup and readiness with scripted calls and native loopback.
(import stdlib.net)
(import stdlib.net.ip)
(cfg windows (import stdlib.net_windows as windows))
(import stdlib.net_windows_socket as core)
(import stdlib.net_windows_winsock as ws)
(import stdlib.byte_buf as buf)
(cfg windows (import stdlib.ffi))
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.test)

(extern (image-module [name : (Ptr u16)]) : u64 (:symbol "GetModuleHandleW"))

(defenum Fault
  (None)
  (InvalidSocket)
  (HandleError)
  (Inheritable)
  (IoctlError)
  (InvalidIoctl)
  (AcceptAddress)
  (StartupError))

(define fault : Fault
  (None))
(define trace : i64
  0)
(define live-leases : i64
  0)
(define last-wsa : i32
  0)
(define last-kernel : u32
  0)
(define listener-socket : u64
  9223372036854775811)
(define accepted-socket : u64
  9223372036854775813)

;: Decimal event order: startup, socket, handle info, kernel error, ioctl,
;: close, cleanup, WSA error, accept. Reset before each asserted transcript.
(define (record [call : i64]) : unit
  (set! trace (+ (* trace 10) call)))

(define (startup [version : u16] [data : (MutPtr ws.WinsockWsaData)])
  (:export-symbol "core_test_startup") : i32
  (record 1)
  (test.assert-true (= version 514) "Winsock 2.2")
  (when (= fault (StartupError)) (return 10055))
  (unsafe
    (set! (deref data).version version))
  (+= live-leases 1)
  0)

(define (cleanup)
  (:export-symbol "core_test_cleanup") : i32
  (record 7)
  (test.assert-true (> live-leases 0) "cleanup owns a lease")
  (-= live-leases 1)
  (set! last-wsa 10093)
  (set! last-kernel 6)
  0)

(define (socket
  [family : i32]
  [kind : i32]
  [protocol : i32]
  [info : (MutPtr ws.WinsockProtocolInfoW)]
  [group : u32]
  [flags : u32])
  (:export-symbol "core_test_socket") : u64
  (record 2)
  (test.assert-true
    (and
      (> live-leases 0)
      (= family 2)
      (= kind 1)
      (= protocol 6)
      (ptr-null? info)
      (= group 0)
      (= flags 129))
    "leased WSASocketW with creation-time no-inherit")
  (when
    (= fault (InvalidSocket))
    (set! last-wsa 10055)
    (return ws.winsock-invalid-socket))
  listener-socket)

(define (handle-info [socket : u64] [flags : (MutPtr u32)]) : i32
  (record 3)
  (test.assert-true
    (and
      (> live-leases 0)
      (or (= socket listener-socket) (= socket accepted-socket))
      (=
        (unsafe
          (ptr-read flags))
        0))
    "handle information receives a leased full-width SOCKET and zero DWORD")
  (when (= fault (HandleError)) (set! last-kernel 4294967294) (return 0))
  (unsafe
    (ptr-write!
      flags
      (if (= fault (Inheritable))
        3
        2)))
  -1)

(define (kernel-error) : u32
  (record 4)
  last-kernel)

(define (ioctl [socket : u64] [command : i32] [value : (MutPtr u32)])
  (:export-symbol "core_test_ioctl") : i32
  (record 5)
  (test.assert-true
    (and
      (> live-leases 0)
      (or (= socket listener-socket) (= socket accepted-socket))
      (= command (cast 2147772030 : i32))
      (=
        (unsafe
          (ptr-read value))
        1))
    "FIONBIO receives signed long and u_long one")
  (match fault
    [(IoctlError)
      (set! last-wsa 10004)
      -1]
    [(InvalidIoctl) 1]
    [_ 0]))

(define (wsa-error)
  (:export-symbol "core_test_error") : i32
  (record 8)
  last-wsa)

(define (close-socket [socket : u64])
  (:export-symbol "core_test_close") : i32
  (record 6)
  (test.assert-true
    (and
      (> live-leases 0)
      (or (= socket listener-socket) (= socket accepted-socket)))
    "rollback or final close owns a live lease")
  (set! last-wsa 10013)
  (set! last-kernel 5)
  -1)

(define (bind-socket
  [socket : u64]
  [name : (Ptr ws.WinsockSockAddr)]
  [size : i32])
  (:export-symbol "core_test_bind") : i32
  (test.assert-true
    (and
      (= socket listener-socket)
      (= size 16)
      (=
        (unsafe
          (deref name).family)
        2))
    "IPv4 listener bind")
  0)

(define (listen [socket : u64] [backlog : i32])
  (:export-symbol "core_test_listen") : i32
  (test.assert-true
    (and (= socket listener-socket) (= backlog 128))
    "listener setup")
  0)

(define (address) : net.SocketAddr
  (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 4660)))

(define (accept
  [socket : u64]
  [name : (MutPtr ws.WinsockSockAddr)]
  [size : (MutPtr i32)])
  (:export-symbol "core_test_accept") : u64
  (record 9)
  (test.assert-true
    (and
      (= socket listener-socket)
      (= live-leases 1)
      (=
        (unsafe
          (ptr-read size))
        28))
    "fresh accept scratch under listener lease")
  (unsafe
    (ptr-write! (ptr-cast name : (MutPtr core.Name)) (core.encode (address)))
    (ptr-write!
      size
      (if (= fault (AcceptAddress))
        15
        16)))
  accepted-socket)

(define clock : i64
  1)

(define (now-ms [_ : i64]) : i64
  clock)

(define (dispatch [_ : i64] [_req : net.NetRequest] [buffer : buf.ByteBuf]) : net.NetReply
  (let
    [calls : i64 0]
    [step
      (cfg
        windows
        (unsafe
          (windows.dispatch-step-with
            (net.NetAdapter 0 now-ms dispatch)
            (core.InjectedHandleInformation handle-info kernel-error)
            _req
            (&mut buffer)
            (&mut calls)))
        (net.Failed (net.error (net.UnsupportedTarget))))]
    (net.NetReply step buffer calls)))

(define (run [op : net.NetOperation] [kind : net.SocketKind] [token : i64]) : net.NetReply
  (let
    [req (net.request op kind token)]
    (set! req.address (address))
    (set! req.value 100)
    (set! req.limits (net.NetLimits (net.NoDeadline) net.never-canceled 8))
    (dispatch 0 req (buf.new))))

(define (check-error [step : net.NetStep] [expected : net.NetError]) : unit
  (match step
    [(Failed e)
      (test.assert-true
        (and
          (= e.kind expected.kind)
          (= e.domain expected.domain)
          (= e.code expected.code))
        "exact tagged error")]
    [_ (io.panic "operation unexpectedly succeeded")]))

(defstruct WsaMapping
  (code i64)
  (kind net.NetErrorKind))

(define (wsa-mapping-cases) : unit
  (let
    [cases
      (array
        (WsaMapping 10004 (net.Interrupted))
        (WsaMapping 10013 (net.PermissionDenied))
        (WsaMapping 10024 (net.ResourceExhausted))
        (WsaMapping 10035 (net.WouldBlock))
        (WsaMapping 10036 (net.WouldBlock))
        (WsaMapping 10037 (net.WouldBlock))
        (WsaMapping 10040 (net.MessageTooLarge))
        (WsaMapping 10047 (net.UnsupportedAddressFamily))
        (WsaMapping 10048 (net.AddressInUse))
        (WsaMapping 10049 (net.AddressNotAvailable))
        (WsaMapping 10050 (net.Unavailable))
        (WsaMapping 10051 (net.NetworkUnreachable))
        (WsaMapping 10053 (net.ConnectionReset))
        (WsaMapping 10054 (net.ConnectionReset))
        (WsaMapping 10055 (net.ResourceExhausted))
        (WsaMapping 10056 (net.AlreadyConnected))
        (WsaMapping 10057 (net.NotConnected))
        (WsaMapping 10058 (net.BrokenPipe))
        (WsaMapping 10060 (net.TimedOut))
        (WsaMapping 10061 (net.ConnectionRefused))
        (WsaMapping 10065 (net.NetworkUnreachable))
        (WsaMapping 10067 (net.ResourceExhausted))
        (WsaMapping 10091 (net.Unavailable))
        (WsaMapping 10092 (net.Unavailable))
        (WsaMapping 10093 (net.Unavailable))
        (WsaMapping 10022 (net.HostFailure))
        (WsaMapping 4294967294 (net.HostFailure)))]
    (for [i (iterator.range 0 (length cases))]
      (let
        [entry (array-ref cases i)]
        [code entry.code]
        [mapped (core.wsa-error (cast code : i32))]
        (test.assert-true
          (and
            (= mapped.kind entry.kind)
            (= mapped.domain (net.WindowsWsa))
            (= mapped.code code))
          "Winsock error mapping for {code}")))))

(define (setup-failure
  [token : i64]
  [failure : Fault]
  [calls : i64]
  [transcript : i64]
  [expected : net.NetError]) : unit
  (set! trace 0)
  (set! fault failure)
  (let
    [leases live-leases]
    [reply
      (run
        (if (< token 0)
          (net.Create)
          (net.Accept))
        (net.Listener)
        token)]
    (test.assert-i64-eq trace transcript "exact setup and rollback order")
    (check-error reply.step expected)
    (test.assert-i64-eq reply.calls calls "setup work")
    (test.assert-i64-eq live-leases leases "setup lease balance")))

(define (create-listener) : i64
  (match (run (net.Create) (net.Listener) -1).step
    [(Created token) token]
    [_ (io.panic "listener setup failed")]))

(define (setup-cases) : unit
  (let
    [kernel (net.NetError (net.Unavailable) (net.WindowsKernel) 4294967294)]
    [inherited (net.error (net.Unavailable))]
    [ioctl-error (net.NetError (net.Unavailable) (net.WindowsWsa) 10004)]
    [resources (net.NetError (net.ResourceExhausted) (net.WindowsWsa) 10055)]
    [invalid (net.error (net.AdapterCorrupt))]
    (setup-failure -1 (StartupError) 1 1 resources)
    (setup-failure -1 (InvalidSocket) 2 1287 resources)
    (setup-failure -1 (HandleError) 3 1234687 kernel)
    (setup-failure -1 (Inheritable) 3 123687 inherited)
    (setup-failure -1 (IoctlError) 4 12358687 ioctl-error)
    (setup-failure -1 (InvalidIoctl) 4 1235687 invalid)
    (set! fault (None))
    (let
      [listener (create-listener)]
      (setup-failure listener (AcceptAddress) 1 968 invalid)
      (setup-failure listener (HandleError) 2 93468 kernel)
      (setup-failure listener (Inheritable) 2 9368 inherited)
      (setup-failure listener (IoctlError) 3 935868 ioctl-error)
      (setup-failure listener (InvalidIoctl) 3 93568 invalid)
      (setup-failure listener (StartupError) 4 935168 resources)
      (set! fault (None))
      (set! trace 0)
      (let
        [reply (run (net.Accept) (net.Listener) listener)]
        (test.assert-i64-eq trace 9351 "accept sets up before child startup")
        (test.assert-i64-eq live-leases 2 "listener and child lease")
        (test.assert-i64-eq reply.calls 4 "accept work")
        (match reply.step
          [(Accepted child peer)
            (test.assert-i64-eq
              (net.socket-addr-port peer)
              4660
              "accepted peer")
            (set! trace 0)
            (check-error
              (run (net.Close) (net.Stream) child).step
              (net.NetError (net.PermissionDenied) (net.WindowsWsa) 10013))
            (test.assert-i64-eq
              trace
              687
              "one close, immediate error, then cleanup")
            (check-error
              (run (net.Close) (net.Stream) child).step
              (net.error (net.Closed)))
            (test.assert-i64-eq trace 687 "ambiguous close never retries")]
          [_ (io.panic "listener unusable after failed accept")]))
      (run (net.Close) (net.Listener) listener)
      (test.assert-i64-eq
        live-leases
        0
        "accepted and listener leases discharged"))))

(defenum WaitScript
  (ReadReady)
  (WriteReady)
  (ConnectReady)
  (TimedOut)
  (Interrupted)
  (BadCount)
  (ForeignSocket)
  (BadSum)
  (Revoke)
  (Native ws.WinsockTable))

(define wait-script : WaitScript
  (ReadReady))
(define waits : i64
  0)
(define revoke-token : i64
  -1)

(define (check-set [set : (MutPtr ws.WinsockFdSet)]) : unit
  (test.assert-true (not (ptr-null? set)) "requested fd_set present")
  (unsafe
    (test.assert-true
      (and
        (= (deref set).count 1)
        (= (deref set).padding 0)
        (= (array-ref (deref set).sockets 0) listener-socket))
      "fresh aligned fd_set prefix and full-width SOCKET")
    (for [i (iterator.range 1 64)]
      (test.assert-true
        (= (array-ref (deref set).sockets i) 0)
        "zero fd_set tail"))))

(define (select
  [nfds : i32]
  [read-set : (MutPtr ws.WinsockFdSet)]
  [write-set : (MutPtr ws.WinsockFdSet)]
  [except-set : (MutPtr ws.WinsockFdSet)]
  [timeout : (Ptr ws.WinsockTimeval)])
  (:export-symbol "core_test_select") : i32
  (+= waits 1)
  (test.assert-true
    (and
      (= nfds 0)
      (not (ptr-null? timeout))
      (=
        (unsafe
          (deref timeout).seconds)
        0)
      (=
        (unsafe
          (deref timeout).microseconds)
        100000))
    "bounded select timeout")
  (match wait-script
    [(Native table)
      (unsafe
        (table.select nfds read-set write-set except-set timeout))]
    [(or (WriteReady) (ConnectReady))
      (test.assert-true (ptr-null? read-set) "read interest omitted")
      (check-set write-set)
      (match wait-script
        [(ConnectReady)
          (check-set except-set)
          (return 2)]
        [_ unit])
      (test.assert-true (ptr-null? except-set) "write-only interest")
      1]
    [_
      (test.assert-true
        (and (ptr-null? write-set) (ptr-null? except-set))
        "read-only interest")
      (check-set read-set)
      (match wait-script
        [(TimedOut)
          (unsafe
            (set! (deref read-set).count 0))
          0]
        [(Interrupted)
          (set! last-wsa 10004)
          -1]
        [(BadCount)
          (unsafe
            (set! (deref read-set).count 2))
          2]
        [(ForeignSocket)
          (unsafe
            (set! (array-ref (deref read-set).sockets 0) 3))
          1]
        [(BadSum) 0]
        [(Revoke)
          (let
            [revoked (run (net.Close) (net.Listener) revoke-token)]
            (match revoked.step
              [(Complete) unit]
              [_ (io.panic "pending wait prevented revocation")])
            (test.assert-i64-eq revoked.calls 0 "wait retains physical close")
            (check-error
              (run (net.WaitRead) (net.Listener) revoke-token).step
              (net.error (net.Closed)))
            (test.assert-i64-eq
              trace
              0
              "socket and lease retained inside select")
            (test.assert-i64-eq live-leases 1 "active wait owns startup")
            1)]
        [_ 1])]))

(cfg
  windows
  (define (readiness-cases [table : ws.WinsockTable]) : unit
    (for [script (iterator.range 0 7)]
      (set!
        wait-script
        (match script
          [0 (ReadReady)]
          [1 (WriteReady)]
          [2 (ConnectReady)]
          [3 (TimedOut)]
          [4 (Interrupted)]
          [5 (BadCount)]
          [_ (ForeignSocket)]))
      (let
        [result
          (unsafe
            (core.wait-one
              table
              listener-socket
              (and (!= script 1) (!= script 2))
              (= script 2)
              100))]
        (match result
          [(Complete) (test.assert-true (< script 3) "readiness set")]
          [(Blocked) (test.assert-i64-eq script 3 "zero with empty set")]
          [(Interrupt) (test.assert-i64-eq script 4 "WSAEINTR")]
          [_
            (test.assert-true
              (>= script 5)
              "valid select result must be accepted")
            (check-error result (net.error (net.AdapterCorrupt)))])))
    (set! wait-script (BadSum))
    (check-error
      (unsafe
        (core.wait-one table listener-socket true false 100))
      (net.error (net.AdapterCorrupt)))
    (let
      [token (create-listener)]
      [req (net.request (net.WaitRead) (net.Listener) token)]
      [before waits]
      (set! req.value 100)
      (set! req.limits (net.NetLimits (net.Deadline 2) net.never-canceled 3))
      (set! clock -1)
      (let
        [reply (dispatch 0 req (buf.new))]
        (check-error reply.step (net.clock-error))
        (test.assert-i64-eq reply.calls 0 "failed clock prevents host wait"))
      (set! clock 2)
      (check-error (dispatch 0 req (buf.new)).step (net.error (net.TimedOut)))
      (test.assert-i64-eq waits before "no zero timeval at expired deadline")
      (set! req.limits (net.NetLimits (net.NoDeadline) net.never-canceled 3))
      (set! wait-script (Revoke))
      (set! revoke-token token)
      (set! trace 0)
      (match (dispatch 0 req (buf.new)).step
        [(Complete) unit]
        [_ (io.panic "claimed select must finish")])
      (test.assert-i64-eq waits (+ before 1) "one select under revoked claim")
      (test.assert-i64-eq
        trace
        687
        "selector finishes before final close and cleanup")
      (test.assert-i64-eq live-leases 0 "revoked owner released")
      (check-error (dispatch 0 req (buf.new)).step (net.error (net.Closed)))
      (test.assert-i64-eq trace 687 "stale wait cannot touch closed descriptor"))))

(cfg
  windows
  (define (check-native-inheritance [token : i64]) : unit
    (unsafe
      (match (core.lock-token token)
        [(Locked slot)
          (match (core.borrow-locked slot)
            [(Owner owner)
              (let
                [flags : u32 0]
                [ok (core.handle-information owner.socket (ptr-addr-of flags))]
                (test.assert-true
                  (and (!= ok 0) (= (bit-and flags 1) 0))
                  "published SOCKET has HANDLE_FLAG_INHERIT clear"))]
            [_ (io.panic "borrow the published socket")])
          (core.unlock slot)]
        [_ (io.panic "claim the published socket")]))))

(cfg
  windows
  (define (native-dispatch [request : net.NetRequest]) : net.NetReply
    (let
      [req request]
      (set! req.limits (net.NetLimits (net.NoDeadline) net.never-canceled 8))
      (windows.dispatch 0 req (buf.new)))))

(cfg
  windows
  (define (close-native [kind : net.SocketKind] [token : i64]) : unit
    (match (native-dispatch (net.request (net.Close) kind token)).step
      [(Complete) unit]
      [_ (io.panic "close the native socket")])))

(cfg
  windows
  (define (native-cases
    [original : ws.WinsockTable]
    [select-table : ws.WinsockTable]) : unit
    (let
      [create (net.request (net.Create) (net.Listener) -1)]
      (set! create.address (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)))
      (let
        [listener
          (match (native-dispatch create).step
            [(Created token) token]
            [_ (io.panic "create a native loopback listener")])]
        [wait (net.request (net.WaitRead) (net.Listener) listener)]
        [before waits]
        (check-native-inheritance listener)
        (set!
          wait.value
          (match (net.wait-slice (windows.adapter) wait.limits)
            [(SliceMs ms) ms]
            [_ (io.panic "compute the no-deadline wait slice")]))
        (set! wait-script (Native original))
        (unsafe
          (ws.winsock-write-published-table! select-table))
        (let
          [start (windows.now-ms 0)]
          [reply (native-dispatch wait)]
          [finish (windows.now-ms 0)]
          (unsafe
            (ws.winsock-write-published-table! original))
          (match reply.step
            [(Blocked) unit]
            [_ (io.panic "native select must time out on an idle listener")])
          (test.assert-i64-eq (+ before 1) waits "one native select call")
          (test.assert-i64-eq 1 reply.calls "one charged host call")
          (test.assert-true
            (and
              (>= start 0)
              (>= (- finish start) 50)
              (< finish (+ start 10000)))
            "native select waits and returns within the global deadline"))
        (let
          [local
            (match (native-dispatch
              (net.request (net.LocalAddress) (net.Listener) listener)).step
              [(Endpoint endpoint) endpoint]
              [_ (io.panic "read the native listener endpoint")])]
          (with
            ([client
                (match (net.tcp-stream-connect
                  (windows.adapter)
                  local
                  (net.NetLimits
                    (net.Deadline (+ (windows.now-ms 0) 10000))
                    net.never-canceled
                    1024))
                  [(StreamOk stream) stream]
                  [_ (io.panic "connect to the native listener")])
                net.cleanup-tcp-stream])
            (let
              [deadline (+ (windows.now-ms 0) 10000)]
              (while (match (native-dispatch wait).step
                [(Complete) false]
                [(Blocked)
                  (let
                    [now (windows.now-ms 0)]
                    (test.assert-true
                      (and (>= now 0) (< now deadline))
                      "connected peer reaches the native listener"))
                  true]
                [_ (io.panic "wait for the native loopback connection")])
                unit))
            (match (native-dispatch
              (net.request (net.Accept) (net.Listener) listener)).step
              [(Accepted child _)
                (check-native-inheritance child)
                (close-native (net.Stream) child)]
              [_ (io.panic "accept the native loopback connection")])))
        (close-native (net.Listener) listener)))))

(define (main) : i64
  (wsa-mapping-cases)
  (cfg
    windows
    (match (unsafe
      (ws.winsock-ensure-table))
      [(WinsockTableErr _) (io.panic "prepare the Winsock export table")]
      [(WinsockTableOk original)
        (let
          [image (image-module (ptr-null : (Ptr u16)))]
          [table original]
          (set!
            table.startup
            (c-fn-check
              (ws.winsock-lookup-startup image (ffi.cstr "core_test_startup"))))
          (set!
            table.cleanup
            (c-fn-check
              (ws.winsock-lookup-cleanup image (ffi.cstr "core_test_cleanup"))))
          (set!
            table.socket
            (c-fn-check
              (ws.winsock-lookup-socket image (ffi.cstr "core_test_socket"))))
          (set!
            table.ioctl
            (c-fn-check
              (ws.winsock-lookup-ioctl image (ffi.cstr "core_test_ioctl"))))
          (set!
            table.last-error
            (c-fn-check
              (ws.winsock-lookup-last-error image (ffi.cstr "core_test_error"))))
          (set!
            table.close
            (c-fn-check
              (ws.winsock-lookup-close image (ffi.cstr "core_test_close"))))
          (set!
            table.bind
            (c-fn-check
              (ws.winsock-lookup-bind image (ffi.cstr "core_test_bind"))))
          (set!
            table.listen
            (c-fn-check
              (ws.winsock-lookup-listen image (ffi.cstr "core_test_listen"))))
          (set!
            table.accept
            (c-fn-check
              (ws.winsock-lookup-accept image (ffi.cstr "core_test_accept"))))
          (set!
            table.select
            (c-fn-check
              (ws.winsock-lookup-select image (ffi.cstr "core_test_select"))))
          (unsafe
            (ws.winsock-write-published-table! table))
          (setup-cases)
          (readiness-cases table)
          (unsafe
            (ws.winsock-write-published-table! original))
          (let
            [select-table original]
            (set! select-table.select table.select)
            (native-cases original select-table))
          42)])
    42))