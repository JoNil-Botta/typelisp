;# Script every host entry, including close. A call past the end or out of
;# order fails the fixture. The injected backend never enters the kernel.
(import stdlib.net)
(import stdlib.tests.net_conformance as conformance)
(import stdlib.net_linux as linux)
(import stdlib.net_linux_sys as sys)
(import stdlib.local_ipc_slots as slots)
(import stdlib.local_ipc_linux as ipc)
(import stdlib.net.ip)
(import stdlib.byte_buf)
(import stdlib.test)
(import stdlib.io)

(defstruct Call
  (number i64)
  (result i64)
  (detail i64))

(define script : (Array Call 64)
  (make-array Call 64))
(define queued : i64
  0)
(define used : i64
  0)
(define tick : i64
  0)
(define cancel-at : i64
  -1)
(define family : i64
  4)
(define peek : i64
  0)
(define capacity : i64
  4)
(define wait-ms : i64
  100)
(define connected? : bool
  false)
(define poll-interest : i64
  1)
(define expire-at : i64
  -1)

(define (now [_ctx : i64]) : i64
  tick)

(define (canceled) : bool
  (= used cancel-at))

(define closing-token : i64
  -1)
(define closing-api : net.NetAdapter
  (net.NetAdapter 0 now linux.unsupported))

(define (reset) : unit
  (test.assert-i64-eq used queued "all expected calls reached")
  (set! used 0)
  (set! queued 0)
  (set! tick 0)
  (set! cancel-at -1)
  (set! expire-at -1))

(define (expect [number : i64] [result : i64] [detail : i64]) : unit
  (set! (array-ref script queued) (Call number result detail))
  (+= queued 1))

(define (endpoint) : net.SocketAddr
  (if (= family 4)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 192 0 2 17) 49153))
    (net.V6 (net.SocketAddrV6 (ip.ipv6 8193 3512 0 0 0 0 0 3) 49153 4294967295))))

(unsafe
  (define (expect-transfer [nr : i64] [data : i64] [size : i64]) : unit
    (cond
      [(= nr 52)
        (expect
          nr
          (if (= (conformance.take-transfer (net.Preflight) 0).result -2)
            -4
            -107)
          0)]
      [(= nr 44)
        (let
          [result
            (unsafe
              (conformance.take-write
                (net.SendTo)
                size
                (int->ptr (cast data : u64) : (Ptr u8))))]
          (set! capacity size)
          (expect nr result 0))]
      [(= nr 47)
        (let
          [msg
            (unsafe
              (ptr-read (int->ptr (cast data : u64) : (Ptr sys.UserMsg))))]
          [iov
            (unsafe
              (ptr-read (int->ptr (cast msg.iov : u64) : (Ptr sys.IoVec))))]
          [step (conformance.take-transfer (net.ReceiveFrom) iov.size)]
          (set! capacity step.size)
          (expect nr step.result 0))]
      [(= nr 3) (expect nr (conformance.take-transfer (net.Close) 0).result 0)]
      [else unit])))

(unsafe
  (define (mock-host
    [nr : i64]
    [a : i64]
    [b : i64]
    [c : i64]
    [d : i64]
    [e : i64]
    [f : i64]) : i64
    (when
      conformance.transfer-active?
      (unsafe
        (expect-transfer nr b c)))
    (test.assert-true (< used queued) "unexpected extra syscall")
    (let
      [expected (array-ref script used)]
      (+= used 1)
      (when (= used expire-at) (set! tick 100))
      (test.assert-i64-eq nr expected.number "syscall order")
      (cond
        [(= nr 41)
          (test.assert-i64-eq
            a
            (if (= family 4)
              2
              10)
            "socket family")
          (test.assert-i64-eq b 526338 "atomic socket flags")]
        [(= nr 72)
          (test.assert-true (and (= b 1030) (= c 0)) "atomic dup flags")]
        [(and (= nr 54) (= expected.detail 0))
          (test.assert-true
            (and
              (= b 41)
              (= c 26)
              (= e 4)
              (=
                (unsafe
                  (ptr-read (int->ptr (cast d : u64) : (Ptr u32))))
                1))
            "IPV6_V6ONLY before bind")]
        [(= nr 54)
          (test.assert-true
            (and
              (= e 4)
              (if (= family 4)
                (and (= b 0) (= c 2))
                (and (= b 41) (= c 16)))
              (=
                (cast
                  (unsafe
                    (ptr-read (int->ptr (cast d : u64) : (Ptr u32))))
                  : i64)
                expected.detail))
            "family-specific hop limit")]
        [(or (= nr 49) (= nr 42))
          (let
            [addr
              (unsafe
                (ptr-read (int->ptr (cast b : u64) : (Ptr sys.Address))))]
            (test.assert-true
              (and
                (= c (sys.address-size family))
                (= addr.port-high 192)
                (= addr.port-low 1)
                (if (= family 4)
                  (= (array-ref addr.v4-or-flow 3) 17)
                  (and (= addr.scope 4294967295) (= (array-ref addr.v6 15) 3))))
              "encoded port/address/scope"))]
        [(or (= nr 51) (= nr 52))
          (let
            [size
              (unsafe
                (int->ptr (cast c : u64) : (MutPtr u32)))]
            (test.assert-true
              (=
                (unsafe
                  (ptr-read size))
                28)
              "socklen reset")
            (when
              (>= closing-token 0)
              (let
                [req (net.request (net.Close) (net.Datagram) closing-token)]
                [query
                  (net.request (net.LocalAddress) (net.Datagram) closing-token)]
                (test.assert-true
                  (match (call closing-api query).step
                    [(Failed failure)
                      (match failure.kind
                        [(Busy) true]
                        [_ false])]
                    [_ false])
                  "second operation sees active lease")
                (set! closing-token -1)
                (let
                  [reply (call closing-api req)]
                  (test.assert-true
                    (and
                      (= reply.calls 0)
                      (match reply.step
                        [(Complete) true]
                        [_ false]))
                    "close defers to active lease"))
                (test.assert-true
                  (match (call closing-api query).step
                    [(Failed failure)
                      (match failure.kind
                        [(Closed) true]
                        [_ false])]
                    [_ false])
                  "operation after revocation sees Closed")
                (test.assert-true
                  (match (call closing-api req).step
                    [(Failed failure)
                      (match failure.kind
                        [(Closed) true]
                        [_ false])]
                    [_ false])
                  "poison precedes kernel close")))
            (unsafe
              (ptr-write! size (cast expected.detail : u32)))
            (unsafe
              (ptr-write!
                (int->ptr (cast b : u64) : (MutPtr sys.Address))
                (sys.native-address (endpoint)))))]
        [(= nr 44)
          (test.assert-true
            (and
              (= c capacity)
              (= d 0)
              (if connected?
                (and (= e 0) (= f 0))
                (and (!= e 0) (= f (sys.address-size family)))))
            "one sendto")]
        [(= nr 47)
          (let
            [p
              (unsafe
                (int->ptr (cast b : u64) : (MutPtr sys.UserMsg)))]
            [msg
              (unsafe
                (ptr-read p))]
            [iov
              (unsafe
                (ptr-read (int->ptr (cast msg.iov : u64) : (Ptr sys.IoVec))))]
            (test.assert-true
              (and
                (= c peek)
                (= msg.flags 0)
                (= msg.iov-len 1)
                (if connected?
                  (and (= msg.name 0) (= msg.name-len 0))
                  (and (!= msg.name 0) (= msg.name-len 28)))
                (= msg.control 0)
                (= msg.control-len 0)
                (= iov.size capacity))
              "clean recvmsg on every attempt")
            (when
              (> capacity 0)
              (unsafe
                (ptr-write! (int->ptr (cast iov.base : u64) : (MutPtr u8)) 211)))
            (unless
              connected?
              (let
                [address (sys.native-address (endpoint))]
                (when (= expected.detail -3) (set! address.family 10))
                (unsafe
                  (ptr-write!
                    (int->ptr (cast msg.name : u64) : (MutPtr sys.Address))
                    address))))
            (set!
              msg.name-len
              (cond
                [(= expected.detail -1) 7]
                [(= expected.detail -2) 29]
                [(= expected.detail -5) 16]
                [connected? 0]
                [else (cast (sys.address-size family) : u32)]))
            (when (= expected.detail -4) (set! msg.control-len 1))
            ;; Failed attempts deliberately dirty the value-result fields too.
            (set!
              msg.flags
              (if (< expected.detail 0)
                32
                (cast expected.detail : u32)))
            (unsafe
              (ptr-write! p msg)))]
        [(= nr 7)
          (let
            [p
              (unsafe
                (int->ptr (cast a : u64) : (MutPtr ipc.LinuxPollFd)))]
            [pollfd
              (unsafe
                (ptr-read p))]
            (test.assert-true
              (and
                (= b 1)
                (= d 0)
                (= e 0)
                (= f 0)
                (=
                  c
                  (if (= poll-interest 4)
                    (- wait-ms tick)
                    wait-ms))
                (= pollfd.fd 17)
                (= pollfd.revents 0)
                (= (cast pollfd.events : i64) poll-interest))
              "bounded clean poll")
            (set! pollfd.revents (cast expected.detail : i16))
            (unsafe
              (ptr-write! p pollfd))
            (+= tick 10))]
        [(= nr 55)
          (when
            (and (= c 4) (or (= expected.detail 111) (= expected.detail 0)))
            (test.assert-i64-eq
              a
              (if (= expected.detail 111)
                17
                18)
              "consume pending error through distinct live descriptors"))
          (let
            [size
              (unsafe
                (int->ptr (cast e : u64) : (MutPtr u32)))]
            (test.assert-true
              (=
                (unsafe
                  (ptr-read size))
                4)
              "option length reset")
            (unsafe
              (ptr-write!
                size
                (cond
                  [(= expected.detail -1) 3]
                  [(= expected.detail -2) 5]
                  [else 4])))
            (unsafe
              (ptr-write!
                (int->ptr (cast d : u64) : (MutPtr u32))
                (cast expected.detail : u32))))]
        [else unit])
      expected.result)))

(define (host) : sys.Host
  (sys.Host
    (sys.Injected
      (lambda ([nr : i64]
        [a : i64]
        [b : i64]
        [c : i64]
        [d : i64]
        [e : i64]
        [f : i64]) : i64
        (unsafe
          (mock-host nr a b c d e f))))
    now))

(define (adapter) : net.NetAdapter
  (unsafe
    (linux.adapter-with-host (host))))

(define (bind [api : net.NetAdapter]) : net.UdpSocket
  (expect 41 17 0)
  (when (= family 6) (expect 54 0 0))
  (expect 49 0 0)
  (match (net.udp-bind api (endpoint) (net.default-limits))
    [(UdpOk socket) socket]
    [_ (io.panic "injected bind")]))

(define (creation) : unit
  (let
    [api (adapter)]
    (set! family 6)
    (expect 41 -22 0)
    (match (net.udp-bind api (endpoint) (net.default-limits))
      [(UdpError failure)
        (test.assert-true (= failure.code 22) "atomic capability unavailable")]
      [(UdpOk socket)
        (net.cleanup-udp-socket socket)
        (io.panic "unexpected socket")])
    (expect 41 17 0)
    (expect 54 -13 0)
    (expect 3 -4 0)
    (match (net.udp-bind api (endpoint) (net.default-limits))
      [(UdpError failure)
        (test.assert-true (= failure.code 13) "v6 failure retains errno")]
      [(UdpOk socket)
        (net.cleanup-udp-socket socket)
        (io.panic "partial v6 bind")])
    (expect 41 17 0)
    (expect 54 0 0)
    (expect 49 -98 0)
    (expect 3 0 0)
    (match (net.udp-bind api (endpoint) (net.default-limits))
      [(UdpError failure) (test.assert-true (= failure.code 98) "bind cleanup")]
      [(UdpOk socket)
        (net.cleanup-udp-socket socket)
        (io.panic "bind failure")])
    (reset)
    (expect 41 17 0)
    (expect 3 0 0)
    (set! cancel-at 1)
    (match (net.udp-bind
      api
      (endpoint)
      (net.NetLimits (net.NoDeadline) canceled 10))
      [(UdpError failure)
        (test.assert-true
          (match failure.kind
            [(Canceled) true]
            [_ false])
          "cancel before setsockopt")]
      [(UdpOk socket)
        (net.cleanup-udp-socket socket)
        (io.panic "canceled construction")])
    (reset)
    (with
      ([socket (bind api) net.cleanup-udp-socket])
      (expect 72 -24 0)
      (match (net.udp-duplicate! (&mut socket))
        [(UdpError failure)
          (test.assert-i64-eq failure.code 24 "dup exhausted")]
        [(UdpOk other)
          (net.cleanup-udp-socket other)
          (io.panic "dup error")])
      (expect 51 0 28)
      (test.assert-true
        (match (net.udp-local-address! (&mut socket))
          [(Address a) (= (net.socket-addr-scope-id a) 4294967295)]
          [_ false])
        "dup failure preserves source")
      (expect 3 -4 0)
      (test.assert-true
        (match (net.udp-close! (&mut socket))
          [(Err failure)
            (match failure.kind
              [(Interrupted) true]
              [_ false])]
          [_ false])
        "ambiguous close"))
    (reset)))

(define (datagrams) : unit
  (let
    [api (adapter)]
    [out (byte_buf.from-string "....")]
    (set! family 4)
    (with
      ([socket (bind api) net.cleanup-udp-socket])
      (expect 52 -107 0)
      (expect 44 2 0)
      (let
        [r
          (net.udp-send-to!
            (&mut socket)
            (byte_buf.as-bytes (& out))
            0
            4
            (endpoint)
            (net.default-limits))]
        (test.assert-true
          (and
            (= r.count 2)
            (match r.status
              [(Err failure)
                (match failure.kind
                  [(PartialDatagram) true]
                  [_ false])]
              [_ false]))
          "short send is terminal"))
      (expect 52 -107 0)
      (expect 47 -4 0)
      (check-error
        (net.udp-try-receive-from!
          (&mut socket)
          (byte_buf.as-mut-bytes (&mut out))
          0
          4)
        (Interrupted)
        4)
      (expect 52 -107 0)
      (expect 47 1 -1)
      (let
        [r
          (net.udp-receive-from!
            (&mut socket)
            (byte_buf.as-mut-bytes (&mut out))
            0
            4
            (net.default-limits))]
        (test.assert-true
          (and
            (= r.count 1)
            r.truncated?
            (= (array-ref out.slots 0) 211)
            (match r.peer
              [(NoPeer) true]
              [_ false])
            (match r.status
              [(Err failure)
                (match failure.kind
                  [(CommittedMetadata) true]
                  [_ false])]
              [_ false]))
          "committed bad address"))
      (set! peek 2)
      (expect 52 -107 0)
      (expect 47 0 8)
      (test.assert-true
        (match (net.udp-try-peek-from!
          (&mut socket)
          (byte_buf.as-mut-bytes (&mut out))
          0
          4).status
          [(Err failure)
            (match failure.kind
              [(CommittedMetadata) true]
              [_ false])]
          [_ false])
        "unexpected peek flags")
      (set! peek 0)
      (expect 52 -107 0)
      (expect 47 -4 -4)
      (expect 52 -107 0)
      (expect 47 -11 -4)
      (expect 7 1 1)
      (expect 52 -107 0)
      (expect 47 -11 0)
      (expect 7 -4 255)
      (expect 7 1 8)
      (expect 52 -107 0)
      (expect 47 -111 0)
      (test.assert-true
        (match (net.udp-receive-from!
          (&mut socket)
          (byte_buf.as-mut-bytes (&mut out))
          0
          4
          (net.default-limits)).status
          [(Err failure) (= failure.code 111)]
          [_ false])
        "recheck after readiness and async error")
      (set! tick 0)
      (set! wait-ms 10)
      (expect 52 -107 0)
      (expect 47 -11 0)
      (expect 7 0 0)
      (test.assert-true
        (match (net.udp-receive-from!
          (&mut socket)
          (byte_buf.as-mut-bytes (&mut out))
          0
          4
          (net.NetLimits (net.Deadline 10) canceled 20)).status
          [(Err failure)
            (match failure.kind
              [(TimedOut) true]
              [_ false])]
          [_ false])
        "absolute expiry after poll")
      (expect 52 -107 0)
      (expect 47 0 0)
      (set! cancel-at queued)
      (let
        [r
          (net.udp-receive-from!
            (&mut socket)
            (byte_buf.as-mut-bytes (&mut out))
            0
            4
            (net.NetLimits (net.NoDeadline) canceled 20))]
        (test.assert-true
          (and (net.status-ok? r.status) (= r.count 0))
          "committed empty packet wins"))
      (expect 3 0 0))
    (reset)))

(define (call [api : net.NetAdapter] [req : net.NetRequest]) : net.NetReply
  (api.dispatch api.context req (byte_buf.new)))

(define (try-data
  [socket : (&mut net.UdpSocket)]
  [operation : net.NetOperation]
  [buf : (&mut byte_buf.ByteBuf)]) : net.NetIoResult
  (match operation
    [(Send) (net.udp-try-send! socket (byte_buf.as-bytes buf) 0 capacity)]
    [(SendTo)
      (net.udp-try-send-to!
        socket
        (byte_buf.as-bytes buf)
        0
        capacity
        (endpoint))]
    [(Receive)
      (net.udp-try-receive! socket (byte_buf.as-mut-bytes buf) 0 capacity)]
    [(ReceiveFrom)
      (net.udp-try-receive-from! socket (byte_buf.as-mut-bytes buf) 0 capacity)]
    [(PeekDatagram)
      (net.udp-try-peek! socket (byte_buf.as-mut-bytes buf) 0 capacity)]
    [(PeekFrom)
      (net.udp-try-peek-from! socket (byte_buf.as-mut-bytes buf) 0 capacity)]
    [_ (io.panic "unexpected fixture operation")]))

(define (check-error
  [r : net.NetIoResult]
  [kind : net.NetErrorKind]
  [code : i64]) : unit
  (test.assert-true
    (and
      (not r.eof?)
      (match r.peer
        [(NoPeer) true]
        [_ false])
      (match r.status
        [(Err failure)
          (and
            (= failure.kind kind)
            (= failure.code code)
            (=
              failure.domain
              (if (= code 0)
                (NoHostCode)
                (LinuxErrno))))]
        [_ false]))
    "portable category, bounded native code and no published peer"))

(define (connected-state-and-errno) : unit
  (let
    [api (adapter)]
    [buf (byte_buf.from-string "....")]
    [connected-ops (array (net.Send) (net.Receive) (net.PeekDatagram))]
    [unconnected-ops (array (net.SendTo) (net.ReceiveFrom) (net.PeekFrom))]
    (with
      ([socket (bind api) net.cleanup-udp-socket])
      (for [op (& connected-ops)]
        (expect 52 -107 0)
        (check-error
          (try-data (&mut socket) (deref op) (&mut buf))
          (NotConnected)
          107))
      (for [op (& unconnected-ops)]
        (expect 52 0 16)
        (check-error
          (try-data (&mut socket) (deref op) (&mut buf))
          (AlreadyConnected)
          0))
      (expect 52 -4 0)
      (check-error (try-data (&mut socket) (Send) (&mut buf)) (Interrupted) 0)
      (expect 52 -11 0)
      (check-error
        (try-data (&mut socket) (ReceiveFrom) (&mut buf))
        (WouldBlock)
        0)
      (expect 52 -13 0)
      (check-error
        (try-data (&mut socket) (PeekFrom) (&mut buf))
        (PermissionDenied)
        13)
      (expect 52 0 29)
      (check-error
        (try-data (&mut socket) (Send) (&mut buf))
        (AdapterCorrupt)
        0)
      (expect 42 0 0)
      (test.assert-true
        (net.status-ok?
          (net.udp-connect! (&mut socket) (endpoint) (net.default-limits)))
        "connect udp")
      (set! connected? true)
      (expect 52 0 16)
      (expect 44 0 0)
      (let
        [r (try-data (&mut socket) (Send) (&mut buf))]
        (check-error r (PartialDatagram) 0)
        (test.assert-i64-eq r.count 0 "zero count on nonempty send"))
      (expect 52 0 16)
      (expect 44 5 0)
      (check-error
        (try-data (&mut socket) (Send) (&mut buf))
        (AdapterCorrupt)
        0)
      (set! capacity 0)
      (expect 52 0 16)
      (expect 44 0 0)
      (test.assert-true
        (net.status-ok? (try-data (&mut socket) (Send) (&mut buf)).status)
        "one empty send")
      (set! capacity 4)
      (expect 52 0 16)
      (expect 47 1 0)
      (test.assert-true
        (net.status-ok? (try-data (&mut socket) (Receive) (&mut buf)).status)
        "connected receive without name storage")
      (expect 52 0 16)
      (expect 47 -111 0)
      (check-error
        (try-data (&mut socket) (Receive) (&mut buf))
        (ConnectionRefused)
        111)
      (set! connected? false)
      (reset)
      (let
        [errors
          (array
            (net.NetError (Interrupted) (LinuxErrno) 4)
            (net.NetError (WouldBlock) (LinuxErrno) 11)
            (net.NetError (PermissionDenied) (LinuxErrno) 13)
            (net.NetError (ResourceExhausted) (LinuxErrno) 12)
            (net.NetError (ResourceExhausted) (LinuxErrno) 105)
            (net.NetError (NotConnected) (LinuxErrno) 89)
            (net.NetError (NotConnected) (LinuxErrno) 107)
            (net.NetError (MessageTooLarge) (LinuxErrno) 90)
            (net.NetError (UnsupportedAddressFamily) (LinuxErrno) 97)
            (net.NetError (AddressInUse) (LinuxErrno) 98)
            (net.NetError (AddressNotAvailable) (LinuxErrno) 99)
            (net.NetError (NetworkUnreachable) (LinuxErrno) 101)
            (net.NetError (NetworkUnreachable) (LinuxErrno) 113)
            (net.NetError (AlreadyConnected) (LinuxErrno) 106)
            (net.NetError (ConnectionRefused) (LinuxErrno) 111)
            (net.NetError (TimedOut) (LinuxErrno) 110)
            (net.NetError (HostFailure) (LinuxErrno) 4095))]
        (for [failure (& errors)]
          (let
            [expected (deref failure)]
            (expect 52 -107 0)
            (expect 44 (neg expected.code) 0)
            (check-error
              (try-data (&mut socket) (SendTo) (&mut buf))
              expected.kind
              expected.code))))
      (expect 52 -107 0)
      (expect 47 -4096 0)
      (check-error
        (try-data (&mut socket) (ReceiveFrom) (&mut buf))
        (AdapterCorrupt)
        0)
      (expect 3 0 0))
    (reset)))

(define (committed-and-retried) : unit
  (let
    [api (adapter)]
    [buf (byte_buf.from-string "....")]
    (with
      ([socket (bind api) net.cleanup-udp-socket])
      (let
        [malformed : (Array i64 3) (array -2 -3 -4)]
        (for [detail (& malformed)]
          (set! (array-ref buf.slots 0) 46)
          (expect 52 -107 0)
          (expect 47 1 (deref detail))
          (let
            [r (try-data (&mut socket) (ReceiveFrom) (&mut buf))]
            (check-error r (CommittedMetadata) 0)
            (test.assert-true
              (and
                (= r.count 1)
                r.truncated?
                (= (array-ref buf.slots 0) 211)
                (= (array-ref buf.slots 1) 46))
              "malformed name or control publishes only the committed prefix"))))
      (set! (array-ref buf.slots 0) 46)
      (expect 52 -107 0)
      (expect 47 5 32)
      (let
        [r
          (net.udp-receive-from!
            (&mut socket)
            (byte_buf.as-mut-bytes (&mut buf))
            0
            4
            (net.default-limits))]
        (check-error r (CommittedMetadata) 0)
        (test.assert-true
          (and (= r.count 0) (not r.truncated?) (= (array-ref buf.slots 0) 46))
          "impossible count copies nothing and terminates"))
      (set! connected? true)
      (set! peek 2)
      (expect 52 0 16)
      (expect 47 1 -5)
      (set! cancel-at queued)
      (let
        [r
          (net.udp-peek!
            (&mut socket)
            (byte_buf.as-mut-bytes (&mut buf))
            0
            4
            (net.NetLimits (net.NoDeadline) canceled 10))]
        (check-error r (CommittedMetadata) 0)
        (test.assert-i64-eq
          r.count
          1
          "bad connected name wins over late cancellation"))
      (expect 52 0 16)
      (expect 47 1 0)
      (set! cancel-at -1)
      (set! expire-at queued)
      (let
        [r
          (net.udp-peek!
            (&mut socket)
            (byte_buf.as-mut-bytes (&mut buf))
            0
            4
            (net.NetLimits (net.Deadline 100) canceled 10))]
        (test.assert-true
          (and (net.status-ok? r.status) (= r.count 1))
          "committed peek wins over expiry"))
      (set! peek 0)
      (set! tick 0)
      (set! poll-interest 4)
      (set! wait-ms 30)
      (expect 52 0 16)
      (expect 44 -11 0)
      (expect 7 1 4)
      (expect 52 0 16)
      (expect 44 -4 0)
      (expect 52 0 16)
      (expect 44 -11 0)
      (expect 7 1 4)
      (expect 52 0 16)
      (expect 44 4 0)
      (set! expire-at queued)
      (set! cancel-at queued)
      (let
        [r
          (net.udp-send!
            (&mut socket)
            (byte_buf.as-bytes (& buf))
            0
            4
            (net.NetLimits (net.Deadline 30) canceled 10))]
        (test.assert-true
          (and (net.status-ok? r.status) (= r.count 4))
          "write-ready race retries under the original limits and commits once"))
      (expect 3 0 0))
    (set! connected? false)
    (set! poll-interest 1)
    (reset)))

(define (create-token [api : net.NetAdapter]) : i64
  (let
    [req (net.request (net.Create) (net.Datagram) -1)]
    (set! req.address (endpoint))
    (set! req.limits (net.default-limits))
    (expect 41 17 0)
    (when (= family 6) (expect 54 0 0))
    (expect 49 0 0)
    (match (call api req).step
      [(Created token) token]
      [_ (io.panic "registry publication")])))

;: Pause the last lease after revocation. A second claim or close cannot
;: access the descriptor, even after the lease wins its cleanup claim.
(define (revoked-before-handoff) : unit
  (let
    [table (slots.make-table 3)]
    [backend (host)]
    [token
      (match (unsafe
        (linux.publish backend (& table) 17 4 (net.Datagram)))
        [(Created t) t]
        [_ (io.panic "interleaving publication")])]
    [slot
      (unsafe
        (slots.lease-acquire (& table) token true))]
    [query (net.request (net.LocalAddress) (net.Datagram) token)]
    (test.assert-i64-eq slot (slots.token-slot token) "claim before revoke")
    (test.assert-i64-eq
      (unsafe
        (slots.token-close! (& table) token))
      slots.close-deferred
      "busy generation revoked")
    (test.assert-true
      (unsafe
        (slots.lease-release! (& table) slot))
      "last claimant wins close")
    (test.assert-true
      (match (unsafe
        (linux.dispatch backend (& table) 0 query (byte_buf.new))).step
        [(Failed failure)
          (match failure.kind
            [(Closed) true]
            [_ false])]
        [_ false])
      "claim before cleanup rejects token")
    (test.assert-true
      (match (unsafe
        (linux.close-token backend (& table) token (byte_buf.new))).step
        [(Failed failure)
          (match failure.kind
            [(Closed) true]
            [_ false])]
        [_ false])
      "second close cannot steal cleanup")
    (expect 3 0 0)
    (test.assert-i64-eq
      (unsafe
        (sys.close-slot! backend (& table) slot))
      0
      "exactly one close")
    (test.assert-true
      (unsafe
        (slots.slot-free? (& table) slot))
      "cleanup frees the generation")
    (reset)))

(define (reused-descriptor) : unit
  (let
    [api (adapter)]
    [old (create-token api)]
    [close (net.request (net.Close) (net.Datagram) old)]
    (expect 3 -4 0)
    (test.assert-true
      (match (call api close).step
        [(Failed failure)
          (and
            (= failure.code 4)
            (match failure.domain
              [(LinuxErrno) true]
              [_ false])
            (match failure.kind
              [(Interrupted) true]
              [_ false]))]
        [_ false])
      "close EINTR")
    (let
      [fresh (create-token api)]
      (test.assert-true (!= old fresh) "fresh generation for same Linux fd")
      (test.assert-i64-eq
        (call api close).calls
        0
        "stale close never enters host")
      (test.assert-i64-eq
        (call api (net.request (net.Duplicate) (net.Datagram) old)).calls
        0
        "stale fcntl")
      (expect 51 0 16)
      (test.assert-true
        (match (call api (net.request (net.LocalAddress) (net.Datagram) fresh)).step
          [(Endpoint _) true]
          [_ false])
        "new owner still live")
      (set! closing-api api)
      (set! closing-token fresh)
      (expect 51 0 16)
      (expect 3 0 0)
      (test.assert-true
        (match (call api (net.request (net.LocalAddress) (net.Datagram) fresh)).step
          [(Endpoint _) true]
          [_ false])
        "last lease performs close")
      (set! close.token (create-token api))
      (expect 3 0 0)
      (test.assert-true
        (match (call api close).step
          [(Complete) true]
          [_ false])
        "new owner close"))
    (reset)))

(define (bad-option [socket : (&mut net.UdpSocket)] [value : i64]) : unit
  (expect 55 0 value)
  (test.assert-true
    (match (net.udp-get-option! socket (net.Broadcast))
      [(OptionError failure)
        (match failure.kind
          [(AdapterCorrupt) true]
          [_ false])]
      [_ false])
    "bad boolean or length"))

(define (bad-poll
  [api : net.NetAdapter]
  [req : net.NetRequest]
  [result : i64]
  [flags : i64]) : unit
  (expect 7 result flags)
  (test.assert-true
    (match (call api req).step
      [(Failed failure)
        (match failure.kind
          [(AdapterCorrupt) true]
          [_ false])]
      [_ false])
    "bad poll result"))

(define (metadata) : unit
  (let
    [api (adapter)]
    (with
      ([socket (bind api) net.cleanup-udp-socket])
      (bad-option (&mut socket) -1)
      (bad-option (&mut socket) -2)
      (bad-option (&mut socket) 2)
      (expect 55 0 65535)
      (test.assert-true
        (match (net.udp-take-error! (&mut socket))
          [(QueryError failure)
            (match failure.kind
              [(AdapterCorrupt) true]
              [_ false])]
          [_ false])
        "bad SO_ERROR")
      (expect 72 18 0)
      (with
        ([other
            (match (net.udp-duplicate! (&mut socket))
              [(UdpOk duplicate) duplicate]
              [_ (io.panic "duplicate UDP socket")])
            net.cleanup-udp-socket])
        (expect 55 0 111)
        (test.assert-true
          (match (net.udp-take-error! (&mut socket))
            [(SocketError failure) (= failure.code 111)]
            [_ false])
          "consumed refusal")
        (expect 55 0 0)
        (test.assert-true
          (match (net.udp-take-error! (&mut other))
            [(NoError) true]
            [_ false])
          "duplicate sees the cleared pending error")
        (expect 3 0 0))
      (expect 3 0 0))
    (let
      [token (create-token api)]
      [req (net.request (net.WaitRead) (net.Datagram) token)]
      (let
        [oversized (byte_buf.with-capacity 65508)]
        (set! oversized.len 65508)
        (let
          [reply
            (api.dispatch
              api.context
              (net.request (net.ReceiveFrom) (net.Datagram) token)
              oversized)]
          (test.assert-true
            (and
              (= reply.calls 0)
              (match reply.step
                [(Failed failure) (= failure.kind (InvalidRange))]
                [_ false]))
            "Linux edge rejects 65508 bytes before entering the host")))
      (set! req.value 100)
      (set! req.limits (net.NetLimits (net.Deadline 17) canceled 10))
      (set! wait-ms 17)
      (expect 7 0 0)
      (test.assert-true
        (match (call api req).step
          [(Blocked) true]
          [_ false])
        "direct wait honors smaller absolute deadline")
      (set! wait-ms 7)
      (expect 7 0 0)
      (test.assert-true
        (match (call api req).step
          [(Blocked) true]
          [_ false])
        "rebuild slice from clock after timeout")
      (set! req.limits (net.default-limits))
      (set! wait-ms 73)
      (set! req.value wait-ms)
      (expect 7 1 16)
      (test.assert-true
        (match (call api req).step
          [(Complete) true]
          [_ false])
        "hangup hands back to operation")
      (bad-poll api req 2 1)
      (bad-poll api req 1 4)
      (bad-poll api req 1 0)
      (bad-poll api req -4096 0)
      (bad-poll api req 0 1)
      (expect 7 1 32)
      (test.assert-true
        (match (call api req).step
          [(Failed failure) (= failure.code 9)]
          [_ false])
        "POLLNVAL")
      (test.assert-i64-eq
        (call api (net.request (net.Close) (net.Datagram) token)).calls
        0
        "lost descriptor number never closed"))
    (reset)))

(define (option-bounds) : unit
  (let
    [api (adapter)]
    [families : (Array i64 2) (array 4 6)]
    [valid : (Array i64 2) (array 1 255)]
    [invalid : (Array i64 2) (array 0 256)]
    (for [af (& families)]
      (set! family (deref af))
      (with
        ([socket (bind api) net.cleanup-udp-socket])
        (for [value (& valid)]
          (expect 54 0 (deref value))
          (test.assert-true
            (match (net.udp-set-option!
              (&mut socket)
              (UnicastHopLimit)
              (deref value))
              [(Option n) (= n (deref value))]
              [_ false])
            "hop limit extrema accepted"))
        (for [value (& invalid)]
          (test.assert-true
            (match (net.udp-set-option!
              (&mut socket)
              (UnicastHopLimit)
              (deref value))
              [(OptionError failure) (= failure.kind (InvalidOption))]
              [_ false])
            "hop limit rejected before syscall"))
        (expect 3 0 0)))
    (let
      [token (create-token api)]
      [req (net.request (GetOption) (Datagram) token)]
      (set! req.option (Broadcast))
      (let
        [reply (call api req)]
        (test.assert-true
          (and
            (= reply.calls 0)
            (match reply.step
              [(Failed failure) (= failure.kind (UnsupportedAddressFamily))]
              [_ false]))
          "Linux capability rejects IPv6 broadcast before syscall"))
      (expect 3 0 0)
      (test.assert-i64-eq
        (call api (net.request (Close) (Datagram) token)).calls
        1
        "close option validation token"))
    (set! family 4)
    (reset)))

;: Native Linux x86-64 ABI, including every value-result field and pad.
(define (abi-layout) : unit
  (test.assert-true
    (and
      (= (comptime (size-of (type sys.Address))) 28)
      (= (comptime (align-of (type sys.Address))) 4)
      (= (comptime (offset-of (type sys.Address) family)) 0)
      (= (comptime (offset-of (type sys.Address) port-high)) 2)
      (= (comptime (offset-of (type sys.Address) port-low)) 3)
      (= (comptime (offset-of (type sys.Address) v4-or-flow)) 4)
      (= (comptime (offset-of (type sys.Address) v6)) 8)
      (= (comptime (offset-of (type sys.Address) scope)) 24)
      (= (comptime (size-of (type sys.IoVec))) 16)
      (= (comptime (align-of (type sys.IoVec))) 8)
      (= (comptime (offset-of (type sys.IoVec) base)) 0)
      (= (comptime (offset-of (type sys.IoVec) size)) 8)
      (= (comptime (size-of (type sys.UserMsg))) 56)
      (= (comptime (align-of (type sys.UserMsg))) 8)
      (= (comptime (offset-of (type sys.UserMsg) name)) 0)
      (= (comptime (offset-of (type sys.UserMsg) name-len)) 8)
      (= (comptime (offset-of (type sys.UserMsg) pad)) 12)
      (= (comptime (offset-of (type sys.UserMsg) iov)) 16)
      (= (comptime (offset-of (type sys.UserMsg) iov-len)) 24)
      (= (comptime (offset-of (type sys.UserMsg) control)) 32)
      (= (comptime (offset-of (type sys.UserMsg) control-len)) 40)
      (= (comptime (offset-of (type sys.UserMsg) flags)) 48)
      (= (comptime (offset-of (type sys.UserMsg) tail)) 52)
      (= (comptime (size-of (type ipc.LinuxPollFd))) 8)
      (= (comptime (align-of (type ipc.LinuxPollFd))) 4)
      (= (comptime (offset-of (type ipc.LinuxPollFd) fd)) 0)
      (= (comptime (offset-of (type ipc.LinuxPollFd) events)) 4)
      (= (comptime (offset-of (type ipc.LinuxPollFd) revents)) 6)
      (= (comptime (size-of (type ipc.LinuxSockLen))) 4)
      (= (comptime (align-of (type ipc.LinuxSockLen))) 4)
      (= (comptime (offset-of (type ipc.LinuxSockLen) value)) 0))
    "Linux user ABI"))

(define (invalid-address? [a : sys.Address] [size : u32] [af : i64]) : bool
  (match (sys.decode a size af)
    [(AddressError _) true]
    [_ false]))

(define (reject-malformed-addresses) : unit
  (set! family 6)
  (let
    [native (sys.native-address (endpoint))]
    (test.assert-true
      (and
        (invalid-address? native 27 6)
        (invalid-address? native 29 6)
        (invalid-address? native 16 4))
      "exact length and family")
    (set! (array-ref native.v4-or-flow 3) 1)
    (test.assert-true (invalid-address? native 28 6) "unexpected IPv6 flowinfo"))
  (set! family 4))

(define (transfer-cases) : unit
  (set! family 4)
  (set! peek 0)
  (expect 41 17 0)
  (expect 49 0 0)
  (conformance.run-udp-transfers (adapter) (endpoint))
  (reset))

(define (main) : i64
  (abi-layout)
  (reject-malformed-addresses)
  (creation)
  (datagrams)
  (connected-state-and-errno)
  (committed-and-retried)
  (metadata)
  (option-bounds)
  (revoked-before-handoff)
  (reused-descriptor)
  (transfer-cases)
  42)