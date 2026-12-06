;# Script every host entry and descriptor, including rollback and lexical close.
(import stdlib.net)
(import stdlib.tests.net_conformance as conformance)
(import stdlib.net_linux as linux)
(import stdlib.net_linux_sys as sys)
(import stdlib.local_ipc_linux as ipc)
(import stdlib.net.ip)
(import stdlib.test)
(import stdlib.io)
(import stdlib.byte_buf)

(defstruct Call
  (nr i64)
  (fd i64)
  (result i64)
  (detail i64))

(define script : (Array Call 64)
  (make-array Call 64))
(define used : i64
  0)
(define queued : i64
  0)
(define cancel-at : i64
  -1)
(define tick : i64
  0)
(define interest : i64
  4)
(define opt-level : i64
  1)
(define opt-name : i64
  4)
(define peek : i64
  0)

(define (expect [nr : i64] [fd : i64] [result : i64] [detail : i64]) : unit
  (set! (array-ref script queued) (Call nr fd result detail))
  (+= queued 1))

(define (reset) : unit
  (test.assert-i64-eq used queued "all calls reached")
  (set! used 0)
  (set! queued 0)
  (set! tick 0)
  (set! cancel-at -1))

(define (now [_ctx : i64]) : i64
  tick)

(define active-token : i64
  -1)
(define active-api : net.NetAdapter
  (net.NetAdapter 0 now linux.unsupported))

(define (dispatch [api : net.NetAdapter] [req : net.NetRequest]) : net.NetReply
  (api.dispatch api.context req (byte_buf.new)))

(define (cancel) : bool
  (= used cancel-at))

(define (limits [work : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline 10) cancel work))

(define (addr) : net.SocketAddr
  (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 43210)))

(define (v6-addr) : net.SocketAddr
  (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 43981) 65535 4294967295)))

(unsafe
  (define (expect-transfer [nr : i64] [data : i64] [size : i64]) : unit
    (cond
      [(= nr 44)
        (expect
          nr
          17
          (unsafe
            (conformance.take-write
              (net.Write)
              size
              (int->ptr (cast data : u64) : (Ptr u8))))
          size)]
      [(= nr 45)
        (let
          [result
            (unsafe
              (conformance.take-read
                size
                (int->ptr (cast data : u64) : (MutPtr u8))))]
          (expect
            nr
            17
            (if (= result -2)
              -4
              result)
            size))]
      [(= nr 3)
        (expect nr 17 (conformance.take-transfer (net.Close) 0).result 0)]
      [else unit])))

(unsafe
  (define (mock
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
    (test.assert-true (< used queued) "extra syscall")
    (let
      [call (array-ref script used)]
      (+= used 1)
      (test.assert-i64-eq nr call.nr "syscall order")
      (unless
        (= nr 7)
        (test.assert-i64-eq a call.fd "exact descriptor or socket family"))
      (cond
        [(= nr 41)
          (test.assert-true (and (= b 526337) (= c 0)) "atomic TCP socket")]
        [(or (= nr 42) (= nr 49))
          (let
            [sa
              (unsafe
                (ptr-read (int->ptr (cast b : u64) : (Ptr sys.Address))))]
            (test.assert-true
              (if (= call.detail 6)
                (and
                  (= c 28)
                  (= sa.family 10)
                  (= sa.port-high 255)
                  (= sa.port-low 255)
                  (= sa.scope 4294967295)
                  (= (array-ref sa.v4-or-flow 0) 0)
                  (= (array-ref sa.v4-or-flow 3) 0)
                  (= (array-ref sa.v6 14) 171)
                  (= (array-ref sa.v6 15) 205))
                (and
                  (= c 16)
                  (= sa.family 2)
                  (= sa.port-high 168)
                  (= sa.port-low 202)
                  (= (array-ref sa.v4-or-flow 0) 127)
                  (= (array-ref sa.v4-or-flow 3) 1)))
              "bind/connect sockaddr"))]
        [(= nr 54)
          (test.assert-true
            (and
              (= b 41)
              (= c 26)
              (= e 4)
              (= f 0)
              (=
                (unsafe
                  (ptr-read (int->ptr (cast d : u64) : (Ptr u32))))
                1))
            "IPV6_V6ONLY before bind")]
        [(= nr 51)
          (let
            [size
              (unsafe
                (int->ptr (cast c : u64) : (MutPtr u32)))]
            (test.assert-i64-eq
              (cast
                (unsafe
                  (ptr-read size))
                : i64)
              28
              "query socklen")
            (unsafe
              (ptr-write!
                (int->ptr (cast b : u64) : (MutPtr sys.Address))
                (sys.native-address (v6-addr)))
              (ptr-write! size (cast call.detail : u32))))]
        [(= nr 50) (test.assert-i64-eq b 128 "listen backlog")]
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
                (= pollfd.fd (cast call.fd : i32))
                (= pollfd.events (cast interest : i16))
                (= pollfd.revents 0)
                (= c (- 10 tick)))
              "poll uses remaining milliseconds and a clean descriptor")
            (set! pollfd.revents (cast call.detail : i16))
            (unsafe
              (ptr-write! p pollfd))
            (+= tick 1))]
        [(= nr 55)
          (let
            [size
              (unsafe
                (int->ptr (cast e : u64) : (MutPtr u32)))]
            [value
              (unsafe
                (int->ptr (cast d : u64) : (MutPtr i32)))]
            (test.assert-true
              (and
                (= b opt-level)
                (= c opt-name)
                (=
                  (unsafe
                    (ptr-read size))
                  4)
                (=
                  (unsafe
                    (ptr-read value))
                  0))
              "option query scratch")
            (unsafe
              (ptr-write! value (cast call.detail : i32)))
            (when
              (= call.detail -2)
              (unsafe
                (ptr-write! size 3))))]
        [(= nr 288)
          (when
            (>= active-token 0)
            (let
              [close (net.request (net.Close) (net.Listener) active-token)]
              [reply (dispatch active-api close)]
              (test.assert-true
                (and
                  (= reply.calls 0)
                  (match reply.step
                    [(Complete) true]
                    [_ false]))
                "close deferred until accept releases lease")
              (set! active-token -1)))
          (let
            [size
              (unsafe
                (int->ptr (cast c : u64) : (MutPtr u32)))]
            (test.assert-true
              (and
                (= d 526336)
                (=
                  (unsafe
                    (ptr-read size))
                  28))
              "atomic accept4")
            (when
              (>= call.result 0)
              (unsafe
                (ptr-write!
                  (int->ptr (cast b : u64) : (MutPtr sys.Address))
                  (sys.native-address
                    (if (= call.detail -16)
                      (v6-addr)
                      (addr)))))
              (unsafe
                (ptr-write!
                  size
                  (cast
                    (if (= call.detail -16)
                      16
                      call.detail)
                    : u32)))))]
        [(or (= nr 45) (= nr 44))
          (test.assert-true
            (and
              (!= b 0)
              (= c call.detail)
              (=
                d
                (if (= nr 44)
                  16384
                  peek))
              (= e 0)
              (= f 0))
            "stream range and per-call flags")]
        [(= nr 72)
          (test.assert-true (and (= b 1030) (= c 0)) "F_DUPFD_CLOEXEC")]
        [(= nr 48) (test.assert-i64-eq b call.detail "shutdown direction")]
        [else unit])
      call.result)))

(define (adapter) : net.NetAdapter
  (unsafe
    (linux.adapter-with-host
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
              (mock nr a b c d e f))))
        now))))

(define (start [raw : i64]) : unit
  (expect 41 2 17 0)
  (expect 42 17 raw 0))

(define (stream-error [result : net.TcpStreamResult]) : net.NetError
  (match result
    [(StreamError failure) failure]
    [(StreamOk s)
      (net.cleanup-tcp-stream s)
      (io.panic "unexpected stream")]))

(define (connect-error [api : net.NetAdapter] [work : i64]) : net.NetError
  (expect 3 17 -4 0)
  (stream-error (net.tcp-stream-connect api (addr) (limits work))))

(define (pending [api : net.NetAdapter]) : unit
  (set! interest 4)
  (let
    [unsupported-errno : (Array i64 2) (array 22 38)]
    [i : i64 0]
    (while (< i 2)
      (let
        [code (array-ref unsupported-errno i)]
        (expect 41 2 (- 0 code) 0)
        (let
          [failure
            (stream-error (net.tcp-stream-connect api (addr) (limits 4)))]
          (test.assert-true
            (and
              (= failure.code code)
              (match failure.kind
                [(Unavailable) true]
                [_ false]))
            "atomic socket is unavailable without fallback")))
      (+= i 1)))
  (expect 41 2 2147483648 0)
  (test.assert-true
    (match (stream-error (net.tcp-stream-connect api (addr) (limits 4))).kind
      [(AdapterCorrupt) true]
      [_ false])
    "out-of-range socket result was not used or closed")
  (reset)
  (let
    [errors : (Array i64 5) (array 111 101 110 104 106)]
    [i : i64 0]
    (while (< i 5)
      (let
        [code (array-ref errors i)]
        (start -115)
        (expect 7 17 1 8)
        (expect 55 17 0 code)
        (let
          [failure (connect-error api 4)]
          (test.assert-true
            (and
              (= failure.code code)
              (match failure.kind
                [(ConnectionRefused) (= code 111)]
                [(NetworkUnreachable) (= code 101)]
                [(TimedOut) (= code 110)]
                [(ConnectionReset) (= code 104)]
                [(AlreadyConnected) (= code 106)]
                [_ false]))
            "pending connect maps kind and retains errno"))
        (reset))
      (+= i 1)))
  (let
    [values : (Array i64 3) (array -1 -2 4096)]
    [i : i64 0]
    (while (< i 3)
      (start -115)
      (expect 7 17 1 4)
      (expect 55 17 0 (array-ref values i))
      (test.assert-true
        (match (connect-error api 8).kind
          [(AdapterCorrupt) true]
          [_ false])
        "malformed SO_ERROR consumed once")
      (reset)
      (+= i 1)))
  (start -106)
  (test.assert-i64-eq (connect-error api 8).code 106 "uncommitted EISCONN")
  (reset)
  (start -115)
  (expect 7 17 1 4)
  (set! cancel-at 3)
  (test.assert-true
    (match (connect-error api 3).kind
      [(Canceled) true]
      [_ false])
    "late cancellation")
  (reset)
  (start -115)
  (expect 7 17 1 4)
  (set! tick 9)
  (test.assert-true
    (match (connect-error api 3).kind
      [(TimedOut) true]
      [_ false])
    "late readiness")
  (reset)
  (start -115)
  (expect 7 17 0 0)
  (test.assert-true
    (match (connect-error api 3).kind
      [(WorkExhausted) true]
      [_ false])
    "bounded spurious wake")
  (reset)
  (start -114)
  (expect 7 17 -4 0)
  (expect 7 17 -11 0)
  (expect 7 17 1 16)
  (expect 55 17 0 114)
  (expect 7 17 1 4)
  (expect 55 17 0 0)
  (match (net.tcp-stream-connect api (addr) (limits 8))
    [(StreamOk s)
      (expect 3 17 0 0)
      (net.cleanup-tcp-stream s)]
    [_ (io.panic "committed connect")])
  (reset)
  (start -4)
  (expect 7 17 1 4)
  (expect 55 17 0 0)
  (match (net.tcp-stream-connect api (addr) (limits 4))
    [(StreamOk s)
      (expect 3 17 0 0)
      (net.cleanup-tcp-stream s)]
    [_ (io.panic "connect interrupted before readiness")])
  (reset))

(define (accept-error [r : net.TcpAcceptResult]) : net.NetError
  (match r
    [(AcceptError failure) failure]
    [(AcceptOk s _)
      (net.cleanup-tcp-stream s)
      (io.panic "unexpected child")]))

(define (listening [api : net.NetAdapter]) : unit
  (set! interest 1)
  (expect 41 10 17 0)
  (expect 54 17 0 0)
  (expect 49 17 0 6)
  (expect 50 17 0 0)
  (expect 51 17 0 28)
  (expect 51 17 0 29)
  (with
    ([listener
        (match (net.tcp-listener-bind api (v6-addr) (limits 4))
          [(ListenerOk l) l]
          [_ (io.panic "IPv6 listener")])
        net.cleanup-tcp-listener])
    (test.assert-true
      (match (net.tcp-listener-local-address! (&mut listener))
        [(Address endpoint)
          (and
            (= (net.socket-addr-port endpoint) 65535)
            (= (net.socket-addr-scope-id endpoint) 4294967295)
            (ip.ip-eq?
              (& (net.socket-addr-ip endpoint))
              (& (net.socket-addr-ip (v6-addr)))))]
        [_ false])
      "IPv6 port and scope round-trip")
    (test.assert-true
      (match (net.tcp-listener-local-address! (&mut listener))
        [(AddressError failure)
          (match failure.kind
            [(AdapterCorrupt) true]
            [_ false])]
        [_ false])
      "oversized getsockname result")
    (expect 3 17 0 0))
  (reset)
  (expect 41 2 17 0)
  (expect 49 17 0 0)
  (expect 50 17 -105 0)
  (expect 3 17 0 0)
  (match (net.tcp-listener-bind api (addr) (limits 3))
    [(ListenerError failure)
      (test.assert-i64-eq failure.code 105 "listen rollback")]
    [(ListenerOk l)
      (net.cleanup-tcp-listener l)
      (io.panic "unexpected listener")])
  (reset)
  (expect 41 2 17 0)
  (expect 49 17 0 0)
  (expect 50 17 0 0)
  (with
    ([l
        (match (net.tcp-listener-bind api (addr) (limits 3))
          [(ListenerOk s) s]
          [_ (io.panic "listener")])
        net.cleanup-tcp-listener])
    (let
      [errors : (Array i64 9) (array 100 71 92 112 64 113 95 101 11)]
      [i : i64 0]
      (while (< i 9)
        (let
          [code (array-ref errors i)]
          (expect 288 17 (- 0 code) 0)
          (let
            [failure (accept-error (net.tcp-listener-try-accept! (&mut l)))]
            (test.assert-true
              (and
                (= failure.code code)
                (match failure.kind
                  [(WouldBlock) true]
                  [_ false]))
              "pending network error retains errno")))
        (+= i 1)))
    (reset)
    (let
      [unsupported-errno : (Array i64 2) (array 38 22)]
      [i : i64 0]
      (while (< i 2)
        (let
          [code (array-ref unsupported-errno i)]
          (expect 288 17 (- 0 code) 0)
          (let
            [failure (accept-error (net.tcp-listener-try-accept! (&mut l)))]
            (test.assert-true
              (and
                (= failure.code code)
                (match failure.kind
                  [(Unavailable) true]
                  [_ false]))
              "unsupported accept4 has no fallback")))
        (+= i 1)))
    (reset)
    (expect 288 17 -100 0)
    (expect 7 17 1 1)
    (expect 288 17 -71 0)
    (test.assert-true
      (match (accept-error (net.tcp-listener-accept! (&mut l) (limits 3))).kind
        [(WorkExhausted) true]
        [_ false])
      "bounded network errors")
    (reset)
    (expect 288 17 -95 0)
    (set! cancel-at 1)
    (test.assert-true
      (match (accept-error (net.tcp-listener-accept! (&mut l) (limits 1))).kind
        [(Canceled) true]
        [_ false])
      "accept cancellation")
    (reset)
    (expect 288 17 -11 0)
    (expect 7 17 1 1)
    (set! tick 9)
    (test.assert-true
      (match (accept-error (net.tcp-listener-accept! (&mut l) (limits 2))).kind
        [(TimedOut) true]
        [_ false])
      "late accept readiness")
    (reset)
    (let
      [malformed : (Array i64 3) (array 15 29 -16)]
      [i : i64 0]
      (while (< i 3)
        (expect 288 17 19 (array-ref malformed i))
        (expect 3 19 -4 0)
        (test.assert-true
          (match (accept-error (net.tcp-listener-try-accept! (&mut l))).kind
            [(AdapterCorrupt) true]
            [_ false])
          "short, oversized or wrong-family child is closed")
        (+= i 1)))
    (reset)
    (expect 288 17 -4 0)
    (expect 288 17 -71 0)
    (expect 7 17 1 1)
    (expect 288 17 -11 0)
    (expect 7 17 1 1)
    (expect 288 17 19 16)
    (match (net.tcp-listener-accept! (&mut l) (limits 6))
      [(AcceptOk s peer)
        (test.assert-i64-eq (net.socket-addr-port peer) 43210 "accepted peer")
        (expect 3 19 0 0)
        (net.cleanup-tcp-stream s)]
      [_ (io.panic "accept after race")])
    (expect 3 17 0 0))
  (reset))

(define (data [api : net.NetAdapter]) : unit
  (start 0)
  (with
    ([s
        (match (net.tcp-stream-connect api (addr) (limits 2))
          [(StreamOk value) value]
          [_ (io.panic "connected stream")])
        net.cleanup-tcp-stream])
    (let
      [bytes (byte_buf.with-capacity 8)]
      (set! bytes.len 8)
      (expect 44 17 3 8)
      (expect 44 17 -104 5)
      (let
        [r
          (net.tcp-stream-write-all!
            (&mut s)
            (byte_buf.as-bytes (& bytes))
            0
            8
            (limits 2))]
        (test.assert-true
          (and
            (= r.count 3)
            (match r.status
              [(Err failure) (= failure.code 104)]
              [_ false]))
          "partial write then reset"))
      (expect 44 17 0 1)
      (test.assert-true
        (match (net.tcp-stream-try-write!
          (&mut s)
          (byte_buf.as-bytes (& bytes))
          0
          1).status
          [(Err failure)
            (match failure.kind
              [(ZeroProgress) true]
              [_ false])]
          [_ false])
        "zero write")
      (expect 45 17 2 8)
      (expect 45 17 0 6)
      (let
        [r
          (net.tcp-stream-read-exact!
            (&mut s)
            (byte_buf.as-mut-bytes (&mut bytes))
            0
            8
            (limits 2))]
        (test.assert-true
          (and
            (= r.count 2)
            (match r.status
              [(Err failure)
                (match failure.kind
                  [(UnexpectedEof) true]
                  [_ false])]
              [_ false]))
          "early EOF"))
      (expect 45 17 3 8)
      (set! peek 2)
      (test.assert-i64-eq
        (net.tcp-stream-try-peek!
          (&mut s)
          (byte_buf.as-mut-bytes (&mut bytes))
          0
          8).count
        3
        "short peek")
      (set! peek 0)
      (test.assert-true
        (match (net.tcp-stream-set-option! (&mut s) (net.UnicastHopLimit) 256)
          [(OptionError failure)
            (match failure.kind
              [(InvalidOption) true]
              [_ false])]
          [_ false])
        "option range")
      (set! opt-level 6)
      (set! opt-name 1)
      (expect 55 17 0 2)
      (test.assert-true
        (match (net.tcp-stream-get-option! (&mut s) (net.NoDelay))
          [(OptionError failure)
            (match failure.kind
              [(AdapterCorrupt) true]
              [_ false])]
          [_ false])
        "malformed boolean option")
      (let
        [unsupported-errno : (Array i64 2) (array 22 38)]
        [i : i64 0]
        (while (< i 2)
          (let
            [code (array-ref unsupported-errno i)]
            (expect 72 17 (- 0 code) 0)
            (match (net.tcp-stream-duplicate! (&mut s))
              [(StreamError failure)
                (test.assert-true
                  (and
                    (= failure.code code)
                    (match failure.kind
                      [(Unavailable) true]
                      [_ false]))
                  "atomic dup unavailable without fallback")]
              [(StreamOk other)
                (net.cleanup-tcp-stream other)
                (io.panic "unexpected duplicate")]))
          (+= i 1)))
      (let
        [invalid-fds : (Array i64 2) (array 17 2147483648)]
        [i : i64 0]
        (while (< i 2)
          (expect 72 17 (array-ref invalid-fds i) 0)
          (test.assert-true
            (match (stream-error (net.tcp-stream-duplicate! (&mut s))).kind
              [(AdapterCorrupt) true]
              [_ false])
            "duplicate rejected an invalid descriptor without closing it")
          (+= i 1)))
      (expect 48 17 0 0)
      (test.assert-true
        (net.status-ok? (net.tcp-stream-shutdown! (&mut s) (net.ShutdownRead)))
        "shutdown read")
      (expect 48 17 -107 2)
      (test.assert-true
        (net.status-ok? (net.tcp-stream-shutdown! (&mut s) (net.ShutdownBoth)))
        "shutdown both normalizes ENOTCONN")
      (expect 72 17 19 0)
      (with
        ([dup
            (match (net.tcp-stream-duplicate! (&mut s))
              [(StreamOk other) other]
              [_ (io.panic "dup")])
            net.cleanup-tcp-stream])
        (expect 3 17 -4 0)
        (test.assert-true
          (match (net.tcp-stream-close! (&mut s))
            [(Err _) true]
            [_ false])
          "ambiguous close")
        (start 0)
        (with
          ([reused
              (match (net.tcp-stream-connect api (addr) (limits 2))
                [(StreamOk value) value]
                [_ (io.panic "fd reuse")])
              net.cleanup-tcp-stream])
          (test.assert-true
            (match (net.tcp-stream-close! (&mut s))
              [(Err _) true]
              [_ false])
            "stale close")
          (expect 48 19 0 1)
          (test.assert-true
            (net.status-ok?
              (net.tcp-stream-shutdown! (&mut dup) (net.ShutdownWrite)))
            "independent duplicate")
          (expect 3 17 0 0))
        (expect 3 19 0 0))))
  (reset))

;: Occupy all registry slots, then revoke the listener during accept4. The
;: accepted child cannot be published; rollback closes it before the last
;: lease closes the original listener. Every duplicate retains its own fd.
(define (full-table [api : net.NetAdapter]) : unit
  (let
    [req (net.request (net.Create) (net.Listener) -1)]
    [tokens : (Array i64 255) (make-array i64 255)]
    (set! req.address (addr))
    (set! req.limits (limits 3))
    (expect 41 2 17 0)
    (expect 49 17 0 0)
    (expect 50 17 0 0)
    (let
      [listener
        (match (dispatch api req).step
          [(Created t) t]
          [_ (io.panic "registry listener")])]
      [i : i64 0]
      (reset)
      (test.assert-true
        (match (dispatch api (net.request (net.Close) (net.Stream) listener)).step
          [(Failed _) true]
          [_ false])
        "wrong kind cannot revoke listener")
      (while (< i 255)
        (expect 72 17 (+ 100 i) 0)
        (set!
          (array-ref tokens i)
          (match (dispatch
            api
            (net.request (net.Duplicate) (net.Listener) listener)).step
            [(Created t) t]
            [_ (io.panic "registry duplicate")]))
        (reset)
        (+= i 1))
      (set! active-api api)
      (set! active-token listener)
      (expect 288 17 18 16)
      (expect 3 18 -4 0)
      (expect 3 17 -4 0)
      (test.assert-true
        (match (dispatch api (net.request (net.Accept) (net.Listener) listener)).step
          [(Failed failure)
            (match failure.kind
              [(ResourceExhausted) true]
              [_ false])]
          [_ false])
        "unpublished accept rollback")
      (reset)
      (test.assert-true
        (match (dispatch api (net.request (net.Close) (net.Listener) listener)).step
          [(Failed failure)
            (match failure.kind
              [(Closed) true]
              [_ false])]
          [_ false])
        "revocation is final")
      (set! i 0)
      (while (< i 255)
        (expect 3 (+ 100 i) 0 0)
        (test.assert-true
          (match (dispatch
            api
            (net.request (net.Close) (net.Listener) (array-ref tokens i))).step
            [(Complete) true]
            [_ false])
          "independent listener close")
        (reset)
        (+= i 1)))))

(define (transfer-cases [api : net.NetAdapter]) : unit
  (start 0)
  (conformance.run-tcp-transfers api (addr))
  (reset))

(define (main) : i64
  (let
    [api (adapter)]
    (pending api)
    (listening api)
    (data api)
    (full-table api)
    (transfer-cases api))
  42)