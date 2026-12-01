;# Scripted Winsock calls in a dedicated PE. Production code still calls the
;# exact C ABI via GetProcAddress. Kernel events stand in for SOCKET owners so
;# the real handle-information check and one-shot cleanup remain observable.
(import stdlib.net_windows_winsock as ws)
(import stdlib.net_windows_socket as core)
(import stdlib.net_windows_udp as udp)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.byte_buf as buf)
(import stdlib.ffi)
(import stdlib.test)
(import stdlib.io)

(extern (image-module [name : (Ptr u16)]) : u64 (:symbol "GetModuleHandleW"))
(extern (event
  [attributes : (Ptr u8)]
  [manual : i32]
  [initial : i32]
  [name : (Ptr u16)]) : u64 (:symbol "CreateEventW"))
(extern (close-event [handle : u64]) : i32 (:symbol "CloseHandle"))

(define error-code : i32
  0)
(define error-reads : i64
  0)
(define creates : i64
  0)
(define closes : i64
  0)
(define peer-calls : i64
  0)
(define data-calls : i64
  0)
(define waits : i64
  0)
(define stop-after-wait? : bool
  false)
(define ioctl-failure : i64
  1)
(define bind-failure : i64
  2)
(define readiness-race : i64
  3)
(define truncated-bad-name : i64
  4)
(define network-reset : i64
  5)
(define close-failure : i64
  6)
(define always-blocked : i64
  7)
(define inherited-handle : i64
  8)
(define invalid-handle : i64
  9)
(define partial-send : i64
  11)
(define oversize-send : i64
  12)
(define malformed-peer : i64
  15)
(define duplicate-failure : i64
  16)
(define wrong-protocol : i64
  17)
(define invalid-kernel-handle : i64
  18)
(define fault : i64
  0)
(define last-socket : u64
  0)
(define stage : i64
  0)
(define ticks : i64
  100)

(define (now-ms [_context : i64]) : i64
  ticks)

(define (script-adapter) : net.NetAdapter
  (net.NetAdapter 0 now-ms script-dispatch))

(define (script-dispatch
  [context : i64]
  [req : net.NetRequest]
  [buffer : buf.ByteBuf]) : net.NetReply
  (cfg
    windows
    (let
      [calls : i64 0]
      [step : net.NetStep
        (unsafe
          (udp.dispatch-step (script-adapter) req (&mut buffer) (&mut calls)))]
      (test.assert-i64-eq context 0 "fixture context")
      (net.NetReply step buffer calls))
    (udp.dispatch context req buffer)))

(define setup-expiry : i64
  19)
(define wait-expiry : i64
  20)
(define committed-at-expiry : i64
  21)

(define (address) : net.SocketAddr
  (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 40000 0)))

(define startups : i64
  0)
(define cleanups : i64
  0)
(define startup-failure : i64
  22)
(define duplicate-open-failure : i64
  23)
(define recycle-socket : i64
  24)
(define duplicate-pending : i64
  25)
(define interrupt-transfer : i64
  26)
(define shared-source : u64
  0)
(define shared-error : i32
  0)

(define (startup [version : u16] [data : (MutPtr ws.WinsockWsaData)])
  (:export-symbol "udp_test_startup") : i32
  (test.assert-true (= version 514) "Winsock 2.2")
  (when (= fault startup-failure) (return 10055))
  (unsafe
    (set! (deref data).version version))
  (+= startups 1)
  0)

(define (cleanup)
  (:export-symbol "udp_test_cleanup") : i32
  (+= cleanups 1)
  (set! error-code 10093)
  0)

(define (last-error)
  (:export-symbol "udp_test_error") : i32
  (+= error-reads 1)
  error-code)

(defstruct SecurityAttributes
  (length u32)
  (descriptor (Ptr u8))
  (inherit i32))

(define (socket
  [af : i32]
  [kind : i32]
  [protocol : i32]
  [info : (MutPtr ws.WinsockProtocolInfoW)]
  [group : u32]
  [flags : u32])
  (:export-symbol "udp_test_socket") : u64
  (test.assert-true (and (= group 0) (= flags 129)) "secure WSASocketW flags")
  (if (ptr-null? info)
    (test.assert-true
      (and
        (=
          af
          (if (= fault recycle-socket)
            2
            23))
        (= kind 2)
        (= protocol 17))
      "new datagram")
    (test.assert-true
      (and (= af -1) (= kind -1) (= protocol -1))
      "FROM_PROTOCOL_INFO"))
  (when
    (or (= fault invalid-handle) (= fault duplicate-open-failure))
    (set! error-code 10055)
    (return (bit-not (cast 0 : u64))))
  (when
    (not (ptr-null? info))
    (let
      [record : ws.WinsockProtocolInfoW
        (unsafe
          (ptr-read info))]
      (set! (array-ref record.words 19) 23)
      (unsafe
        (ptr-write! info record))))
  (+= creates 1)
  (when
    (= fault invalid-kernel-handle)
    (set! last-socket 1234605616436508552)
    (return last-socket))
  (when (= fault setup-expiry) (set! ticks 120))
  (set! stage 1)
  (when (= fault recycle-socket) (return last-socket))
  (let
    [attrs : SecurityAttributes (SecurityAttributes 24 (ptr-null : (Ptr u8)) 1)]
    (set!
      last-socket
      (event
        (if (= fault inherited-handle)
          (unsafe
            (ptr-cast (ptr-addr-of attrs) : (Ptr u8)))
          (ptr-null : (Ptr u8)))
        0
        0
        (ptr-null : (Ptr u16)))))
  (test.assert-true (!= last-socket 0) "event owner")
  last-socket)

(define (duplicate-info
  [s : u64]
  [pid : u32]
  [info : (MutPtr ws.WinsockProtocolInfoW)])
  (:export-symbol "udp_test_duplicate") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (!= pid 0)
      (=
        (array-ref
          (unsafe
            (deref info).words)
          0)
        0)
      (=
        (array-ref
          (unsafe
            (deref info).words)
          156)
        0))
    "fresh protocol-info scratch")
  (if (= fault duplicate-failure)
    (begin
      (set! error-code 10055)
      -1)
    (let
      [record : ws.WinsockProtocolInfoW
        (ws.WinsockProtocolInfoW (make-array u32 157))]
      (set!
        (array-ref record.words 19)
        (if (= fault wrong-protocol)
          2
          23))
      (set! (array-ref record.words 22) 2)
      (set! (array-ref record.words 23) 17)
      (unsafe
        (ptr-write! info record))
      0)))

(define (ioctl [s : u64] [command : i32] [value : (MutPtr u32)])
  (:export-symbol "udp_test_ioctl") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (= command (cast 2147772030 : i32))
      (=
        (unsafe
          (ptr-read value))
        1)
      (= stage 1))
    "FIONBIO setup")
  (unsafe
    (ptr-write! value 0))
  (set! stage 2)
  (if (= fault ioctl-failure)
    (begin
      (set! error-code 10045)
      -1)
    0))

(define (set-option
  [s : u64]
  [level : i32]
  [name : i32]
  [data : (Ptr u8)]
  [length : i32])
  (:export-symbol "udp_test_set") : i32
  (test.assert-true
    (and
      (= stage 2)
      (= s last-socket)
      (= level 41)
      (= name 27)
      (= length 4)
      (=
        (unsafe
          (ptr-read (ptr-cast data : (Ptr i32))))
        1))
    "four-byte IPV6_V6ONLY before bind")
  (set! stage 3)
  0)

(define (bind-event [s : u64] [name : (Ptr ws.WinsockSockAddr)] [size : i32])
  (:export-symbol "udp_test_bind") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (=
        stage
        (if (= fault recycle-socket)
          2
          3))
      (=
        size
        (if (= fault recycle-socket)
          16
          28))
      (=
        (unsafe
          (deref name).family)
        (if (= fault recycle-socket)
          2
          23)))
    "bind family and order")
  (set! stage 4)
  (if (= fault bind-failure)
    (begin
      (set! error-code 10048)
      -1)
    0))

(define (close-socket [s : u64])
  (:export-symbol "udp_test_close") : i32
  (+= closes 1)
  (when
    (= fault invalid-kernel-handle)
    (test.assert-true
      (= s 1234605616436508552)
      "full-width SOCKET reached rollback")
    (set! error-code 10004)
    (return -1))
  (when
    (= fault recycle-socket)
    (test.assert-true (= s last-socket) "recycled event handle")
    (return 0))
  (test.assert-true
    (and (= s last-socket) (!= (close-event s) 0))
    "exactly one close")
  ;; A setup error must already have been captured.
  (set! error-code 10004)
  (if (= fault close-failure)
    -1
    0))

(define (peer
  [s : u64]
  [name : (MutPtr ws.WinsockSockAddr)]
  [size : (MutPtr i32)])
  (:export-symbol "udp_test_peer") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (=
        (unsafe
          (ptr-read size))
        28)
      (=
        (unsafe
          (deref name).family)
        0))
    "fresh peer preflight")
  (+= peer-calls 1)
  (when
    (= fault malformed-peer)
    (unsafe
      (ptr-write! size -1))
    (return 0))
  (set! error-code 10057)
  -1)

(define (send-to
  [s : u64]
  [data : (Ptr u8)]
  [n : i32]
  [flags : i32]
  [to : (Ptr ws.WinsockSockAddr)]
  [size : i32])
  (:export-symbol "udp_test_send") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (not (ptr-null? data))
      (= flags 0)
      (= size 28)
      (=
        (unsafe
          (deref to).family)
        23))
    "sendto ABI and addressable empty view")
  (+= data-calls 1)
  (cond
    [(= fault partial-send) 0]
    [(= fault oversize-send)
      (set! error-code 10040)
      -1]
    [else n]))

(define option-calls : i64
  0)

(define (get-option
  [s : u64]
  [level : i32]
  [name : i32]
  [data : (MutPtr u8)]
  [size : (MutPtr i32)])
  (:export-symbol "udp_test_get") : i32
  (test.assert-true
    (and
      (or
        (= s last-socket)
        (and (= fault duplicate-pending) (= s shared-source)))
      (= level 65535)
      (= name 4103)
      (=
        (unsafe
          (ptr-read size))
        4))
    "SO_ERROR query ABI")
  (+= option-calls 1)
  (when
    (= fault duplicate-pending)
    (unsafe
      (ptr-write! (ptr-cast data : (MutPtr i32)) shared-error))
    (set! shared-error 0)
    (return 0))
  (unsafe
    (ptr-write! (ptr-cast data : (MutPtr i32)) 10054)
    (ptr-write! size 3))
  0)

(define (receive-from
  [s : u64]
  [data : (MutPtr u8)]
  [n : i32]
  [flags : i32]
  [from : (MutPtr ws.WinsockSockAddr)]
  [size : (MutPtr i32)])
  (:export-symbol "udp_test_receive") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (not (ptr-null? data))
      (=
        (unsafe
          (ptr-read size))
        28)
      (=
        (unsafe
          (deref from).family)
        0))
    "fresh fromlen and addressable buffer")
  (+= data-calls 1)
  (unsafe
    (ptr-write! (ptr-cast from : (MutPtr core.Name)) (core.encode (address))))
  (cond
    [(or
      (= fault always-blocked)
      (= fault wait-expiry)
      (and (= fault readiness-race) (< data-calls 3)))
      (unsafe
        (ptr-write! size -1))
      (set! error-code 10035)
      -1]
    [(= fault truncated-bad-name)
      (test.assert-true (and (= n 0) (= flags 2)) "MSG_PEEK at zero capacity")
      (unsafe
        (ptr-write! size 16))
      (set! error-code 10040)
      -1]
    [(= fault interrupt-transfer)
      (set! error-code 10004)
      -1]
    [(= fault network-reset)
      (set! error-code 10054)
      -1]
    [else
      (test.assert-true (and (= n 1) (= flags 0)) "receive shape")
      (when (= fault committed-at-expiry) (set! ticks 120))
      (unsafe
        (ptr-write! data 213))
      1]))

(define (select-read
  [nfds : i32]
  [read-set : (MutPtr ws.WinsockFdSet)]
  [write-set : (MutPtr ws.WinsockFdSet)]
  [except-set : (MutPtr ws.WinsockFdSet)]
  [timeout : (Ptr ws.WinsockTimeval)])
  (:export-symbol "udp_test_select") : i32
  (test.assert-true
    (and
      (= nfds 0)
      (ptr-null? write-set)
      (ptr-null? except-set)
      (not (ptr-null? read-set))
      (=
        (unsafe
          (deref read-set).count)
        1)
      (=
        (array-ref
          (unsafe
            (deref read-set).sockets)
          0)
        last-socket)
      (=
        (unsafe
          (deref timeout).seconds)
        0)
      (=
        (unsafe
          (deref timeout).microseconds)
        (if (= fault wait-expiry)
          20000
          100000)))
    "bounded fresh select")
  (+= waits 1)
  (when (= fault wait-expiry) (set! ticks 120))
  (if (= waits 1)
    (begin
      (unsafe
        (set! (deref read-set).count 0))
      0)
    1))

(define (cancel-probe) : bool
  (and stop-after-wait? (> waits 0)))

;: Use one live kernel event for two disjoint synthetic SOCKET lifetimes.
;: A stale token must never reach the provider after the number is recycled.
(define (reused-handle) : unit
  (set! fault recycle-socket)
  (set! last-socket (event (ptr-null : (Ptr u8)) 0 0 (ptr-null : (Ptr u16))))
  (test.assert-true (!= last-socket 0) "event for handle reuse")
  (let
    [host : net.NetAdapter (script-adapter)]
    [req : net.NetRequest (net.request (net.Create) (net.Datagram) -1)]
    [old-token : i64 -1]
    [before : i64 closes]
    (set! req.address (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)))
    (set! req.limits (net.default-limits))
    (for [i (iterator.range 0 2)]
      (match (host.dispatch 0 req (buf.new)).step
        [(Created token)
          (when
            (= i 1)
            (test.assert-true
              (!= old-token token)
              "new generation for reused SOCKET")
            (match (host.dispatch
              0
              (net.request (net.Close) (net.Datagram) old-token)
              (buf.new)).step
              [(Failed e)
                (match e.kind
                  [(Closed) unit]
                  [_ (io.panic "stale error kind")])]
              [_ (io.panic "closed new owner by stale token")])
            (test.assert-i64-eq
              closes
              (+ before 1)
              "no native close for stale token"))
          (set! old-token token)
          (match (host.dispatch
            0
            (net.request (net.Close) (net.Datagram) token)
            (buf.new)).step
            [(Complete) unit]
            [_ (io.panic "close live generation")])]
        [_ (io.panic "recycled socket bind")]))
    (test.assert-i64-eq closes (+ before 2) "one close per numeric lifetime"))
  (test.assert-true (!= (close-event last-socket) 0) "release fixture event"))

(define (run-cases) : unit
  (cfg
    windows
    (match (core.create-error (ws.WinsockLoadUnavailable 126))
      [(Failed e)
        (test.assert-i64-eq e.code 126 "loader-provided GetLastError")
        (match e.domain
          [(WindowsKernel) unit]
          [_ (io.panic "loader code domain")])]
      [_ (io.panic "loader failure")])
    unit)
  (reused-handle)
  (set! fault setup-expiry)
  (match (net.udp-bind
    (script-adapter)
    (address)
    (net.NetLimits (net.Deadline 120) net.never-canceled 30))
    [(UdpError e)
      (match e.kind
        [(TimedOut) unit]
        [_ (io.panic "compound setup deadline")])]
    [(UdpOk bad)
      (net.cleanup-udp-socket bad)
      (io.panic "expired setup")])
  (test.assert-i64-eq stage 1 "expiry before FIONBIO")
  (test.assert-i64-eq closes creates "deadline setup cleanup")
  (set! ticks 100)
  (set! fault invalid-kernel-handle)
  (match (net.udp-bind (script-adapter) (address) (net.default-limits))
    [(UdpError e)
      (test.assert-i64-eq e.code 6 "GetLastError preserved across closesocket")
      (match e.domain
        [(WindowsKernel) unit]
        [_ (io.panic "kernel error domain")])]
    [(UdpOk bad)
      (net.cleanup-udp-socket bad)
      (io.panic "invalid kernel handle")])
  (test.assert-i64-eq closes creates "kernel failure cleanup")
  (set! fault inherited-handle)
  (while (<= fault invalid-handle)
    (match (net.udp-bind (script-adapter) (address) (net.default-limits))
      [(UdpError e)
        (if (= fault inherited-handle)
          (match e.kind
            [(Unavailable) unit]
            [_ (io.panic "inherited event")])
          (test.assert-i64-eq e.code 10055 "INVALID_SOCKET"))]
      [(UdpOk bad)
        (net.cleanup-udp-socket bad)
        (io.panic "bad handle publication")])
    (test.assert-i64-eq closes creates "handle rejection cleanup")
    (+= fault 1))
  (set! fault ioctl-failure)
  (while (<= fault bind-failure)
    (match (net.udp-bind (script-adapter) (address) (net.default-limits))
      [(UdpError e)
        (test.assert-i64-eq
          e.code
          (if (= fault ioctl-failure)
            10045
            10048)
          "immediate error before close")]
      [(UdpOk bad)
        (net.cleanup-udp-socket bad)
        (io.panic "construction should fail")])
    (test.assert-i64-eq closes creates "unpublished owner cleanup")
    (+= fault 1))
  (match (net.udp-bind (script-adapter) (address) (net.default-limits))
    [(UdpError _) (io.panic "injected bind")]
    [(UdpOk owner)
      (with
        ([s owner net.cleanup-udp-socket])
        (let
          [out : buf.ByteBuf (buf.push (buf.new) (cast 0 : u8))]
          [result : net.NetIoResult
            (net.udp-receive-from!
              (&mut s)
              (buf.as-mut-bytes (&mut out))
              0
              1
              (net.default-limits))]
          (test.assert-true
            (net.status-ok? result.status)
            "readiness race eventually commits")
          (test.assert-i64-eq
            (cast (buf.ref (& out) 0) : i64)
            213
            "committed byte")
          (test.assert-i64-eq peer-calls 3 "one preflight per attempt")
          (test.assert-i64-eq data-calls 3 "one transfer per attempt")
          (test.assert-i64-eq waits 3 "timeout then readiness then would-block")
          (let
            [before : i64 data-calls]
            (test.assert-true
              (net.status-ok?
                (net.udp-try-send-to!
                  (&mut s)
                  (buf.as-bytes (& out))
                  0
                  0
                  (address)).status)
              "empty send")
            (set! fault partial-send)
            (match (net.udp-send-to!
              (&mut s)
              (buf.as-bytes (& out))
              0
              1
              (address)
              (net.default-limits)).status
              [(Err e)
                (match e.kind
                  [(PartialDatagram) unit]
                  [_ (io.panic "short send kind")])]
              [_ (io.panic "short send")])
            (set! fault oversize-send)
            (match (net.udp-send-to!
              (&mut s)
              (buf.as-bytes (& out))
              0
              1
              (address)
              (net.default-limits)).status
              [(Err e) (test.assert-i64-eq e.code 10040 "oversize send")]
              [_ (io.panic "message too large")])
            (set! fault malformed-peer)
            (match (net.udp-try-send-to!
              (&mut s)
              (buf.as-bytes (& out))
              0
              1
              (address)).status
              [(Err e)
                (match e.kind
                  [(AdapterCorrupt) unit]
                  [_ (io.panic "malformed peer")])]
              [_ (io.panic "preflight accepted")])
            (test.assert-i64-eq
              (- data-calls before)
              3
              "no retry or data after bad preflight"))
          (match (net.udp-take-error! (&mut s))
            [(QueryError e)
              (match e.kind
                [(AdapterCorrupt) unit]
                [_ (io.panic "invalid optlen")])]
            [_ (io.panic "malformed SO_ERROR")])
          (test.assert-i64-eq option-calls 1 "consuming query is never retried")
          (let
            [source : u64 last-socket]
            [closed-before : i64 closes]
            (set! fault startup-failure)
            (match (net.udp-duplicate! (&mut s))
              [(UdpError e)
                (test.assert-i64-eq e.code 10055 "fresh startup failure")]
              [(UdpOk bad)
                (net.cleanup-udp-socket bad)
                (io.panic "duplicate without lease")])
            (test.assert-i64-eq
              (- startups cleanups)
              1
              "failed startup needs no cleanup")
            (set! fault duplicate-open-failure)
            (match (net.udp-duplicate! (&mut s))
              [(UdpError e)
                (test.assert-i64-eq e.code 10055 "WSASocketW duplicate failure")]
              [(UdpOk bad)
                (net.cleanup-udp-socket bad)
                (io.panic "unexpected duplicate descriptor")])
            (test.assert-i64-eq
              (- startups cleanups)
              1
              "failed WSASocketW balances lease")
            (set! fault duplicate-failure)
            (match (net.udp-duplicate! (&mut s))
              [(UdpError e) (test.assert-i64-eq e.code 10055 "duplicate error")]
              [(UdpOk bad)
                (net.cleanup-udp-socket bad)
                (io.panic "bad duplicate")])
            (test.assert-i64-eq
              closes
              closed-before
              "source survives duplicate failure")
            (set! fault wrong-protocol)
            (match (net.udp-duplicate! (&mut s))
              [(UdpError e)
                (match e.kind
                  [(AdapterCorrupt) unit]
                  [_ (io.panic "invalid protocol info")])]
              [(UdpOk bad)
                (net.cleanup-udp-socket bad)
                (io.panic "invalid duplicate")])
            (test.assert-i64-eq
              closes
              (+ closed-before 1)
              "redeemed malformed duplicate closed")
            (set! last-socket source)
            (set! fault duplicate-pending)
            (set! shared-source source)
            (set! shared-error 10054)
            (match (net.udp-duplicate! (&mut s))
              [(UdpError _) (io.panic "duplicate shared pending error")]
              [(UdpOk dup)
                (with
                  ([d dup net.cleanup-udp-socket])
                  (test.assert-true
                    (!= source last-socket)
                    "distinct duplicate SOCKET")
                  (match (net.udp-take-error! (&mut d))
                    [(SocketError e)
                      (test.assert-i64-eq
                        e.code
                        10054
                        "duplicate consumes reset")]
                    [_ (io.panic "duplicate pending error")])
                  (match (net.udp-take-error! (&mut s))
                    [(NoError) unit]
                    [_ (io.panic "source retained consumed error")]))])
            (set! last-socket source))
          (set! fault interrupt-transfer)
          (let
            [before : i64 data-calls]
            [wait-before : i64 waits]
            (match (net.udp-try-receive-from!
              (&mut s)
              (buf.as-mut-bytes (&mut out))
              0
              1).status
              [(Err e)
                (match e.kind
                  [(Interrupted)
                    (test.assert-i64-eq e.code 10004 "WSAEINTR retained")]
                  [_ (io.panic "interrupt kind")])]
              [_ (io.panic "interrupted try succeeded")])
            (test.assert-i64-eq
              data-calls
              (+ before 1)
              "try does not retry interrupt")
            (set! fault always-blocked)
            (match (net.udp-try-receive-from!
              (&mut s)
              (buf.as-mut-bytes (&mut out))
              0
              1).status
              [(Err e)
                (match e.kind
                  [(WouldBlock)
                    (test.assert-i64-eq e.code 10035 "WSAEWOULDBLOCK retained")]
                  [_ (io.panic "would-block kind")])]
              [_ (io.panic "would-block try succeeded")])
            (test.assert-i64-eq data-calls (+ before 2) "one transfer per try")
            (test.assert-i64-eq waits wait-before "try never polls"))
          (set! fault truncated-bad-name)
          (let
            [peek : net.NetIoResult
              (net.udp-try-peek-from!
                (&mut s)
                (buf.as-mut-bytes (&mut out))
                0
                0)]
            (match peek.status
              [(Err e)
                (match e.kind
                  [(CommittedMetadata) unit]
                  [_ (io.panic "metadata kind")])]
              [_ (io.panic "short name")])
            (test.assert-true
              (and (= peek.count 0) peek.truncated?)
              "committed zero truncation")
            (match peek.peer
              [(NoPeer) unit]
              [_ (io.panic "partial peer")]))
          (set! fault network-reset)
          (match (net.udp-try-receive-from!
            (&mut s)
            (buf.as-mut-bytes (&mut out))
            0
            1).status
            [(Err e) (test.assert-i64-eq e.code 10054 "deferred reset")]
            [_ (io.panic "reset")])
          (set! fault always-blocked)
          (set! waits 0)
          (set! stop-after-wait? true)
          (match (net.udp-receive-from!
            (&mut s)
            (buf.as-mut-bytes (&mut out))
            0
            1
            (net.NetLimits (net.NoDeadline) cancel-probe 20)).status
            [(Err e)
              (match e.kind
                [(Canceled) unit]
                [_ (io.panic "cancel kind")])]
            [_ (io.panic "cancel after select")])
          (test.assert-i64-eq waits 1 "cancel after first sliced wait")
          (let
            [finite : net.NetLimits
              (net.NetLimits (net.Deadline 120) net.never-canceled 20)]
            (set! stop-after-wait? false)
            (set! waits 0)
            (set! fault wait-expiry)
            (match (net.udp-receive-from!
              (&mut s)
              (buf.as-mut-bytes (&mut out))
              0
              1
              finite).status
              [(Err e)
                (match e.kind
                  [(TimedOut) unit]
                  [_ (io.panic "wait deadline kind")])]
              [_ (io.panic "deadline lost")])
            (test.assert-i64-eq waits 1 "one finite slice until expiry")
            (set! ticks 100)
            (set! fault committed-at-expiry)
            (test.assert-true
              (net.status-ok?
                (net.udp-receive-from!
                  (&mut s)
                  (buf.as-mut-bytes (&mut out))
                  0
                  1
                  finite).status)
              "committed datagram beats expiry")
            (test.assert-i64-eq ticks 120 "expiry during native receive"))
          (set! fault close-failure)
          (match (net.udp-close! (&mut s))
            [(Err e) (test.assert-i64-eq e.code 10004 "close failure")]
            [_ (io.panic "ambiguous close")])))])
  (test.assert-i64-eq
    startups
    cleanups
    "every successful startup cleaned exactly once")
  (test.assert-true (> error-reads 0) "WSAGetLastError called")
  (test.assert-i64-eq closes creates "lexical close did not retry"))

(define (main) : i64
  (match (ws.winsock-acquire)
    [(WinsockAcquireErr _) (io.panic "acquire Winsock")]
    [(WinsockAcquired owner)
      (with
        ([lease owner ws.cleanup-winsock-lease])
        (match (unsafe
          (ws.winsock-table-for-lease (& lease)))
          [(WinsockTableErr _) (io.panic "table")]
          [(WinsockTableOk original)
            (let
              [image : u64 (image-module (ptr-null : (Ptr u16)))]
              [table : ws.WinsockTable original]
              (set!
                table.startup
                (c-fn-check
                  (ws.winsock-lookup-startup
                    image
                    (ffi.cstr "udp_test_startup"))))
              (set!
                table.cleanup
                (c-fn-check
                  (ws.winsock-lookup-cleanup
                    image
                    (ffi.cstr "udp_test_cleanup"))))
              (set!
                table.socket
                (c-fn-check
                  (ws.winsock-lookup-socket image (ffi.cstr "udp_test_socket"))))
              (set!
                table.ioctl
                (c-fn-check
                  (ws.winsock-lookup-ioctl image (ffi.cstr "udp_test_ioctl"))))
              (set!
                table.set-option
                (c-fn-check
                  (ws.winsock-lookup-set-option image (ffi.cstr "udp_test_set"))))
              (set!
                table.bind
                (c-fn-check
                  (ws.winsock-lookup-bind image (ffi.cstr "udp_test_bind"))))
              (set!
                table.close
                (c-fn-check
                  (ws.winsock-lookup-close image (ffi.cstr "udp_test_close"))))
              (set!
                table.peer-name
                (c-fn-check
                  (ws.winsock-lookup-peer-name image (ffi.cstr "udp_test_peer"))))
              (set!
                table.receive-from
                (c-fn-check
                  (ws.winsock-lookup-receive-from
                    image
                    (ffi.cstr "udp_test_receive"))))
              (set!
                table.send-to
                (c-fn-check
                  (ws.winsock-lookup-send-to image (ffi.cstr "udp_test_send"))))
              (set!
                table.get-option
                (c-fn-check
                  (ws.winsock-lookup-get-option image (ffi.cstr "udp_test_get"))))
              (set!
                table.duplicate-socket
                (c-fn-check
                  (ws.winsock-lookup-duplicate-socket
                    image
                    (ffi.cstr "udp_test_duplicate"))))
              (set!
                table.select
                (c-fn-check
                  (ws.winsock-lookup-select image (ffi.cstr "udp_test_select"))))
              (set!
                table.last-error
                (c-fn-check
                  (ws.winsock-lookup-last-error
                    image
                    (ffi.cstr "udp_test_error"))))
              (unsafe
                (ws.winsock-write-published-table! table))
              (run-cases)
              (unsafe
                (ws.winsock-write-published-table! original)))]))])
  42)