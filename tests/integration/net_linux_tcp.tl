;# One listening owner on a kernel-assigned port and one joined echo client.
(import stdlib.net)
(import stdlib.net_linux as linux)
(import stdlib.net.ip)
(import stdlib.byte_buf)
(import stdlib.thread)
(import stdlib.test)
(import stdlib.io)

(define (loopback [family : i64] [port : i64]) : net.SocketAddr
  (if (= family 4)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port))
    (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) port 0))))

(define (limits [ms : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline (+ (linux.now-ms 0) ms)) net.never-canceled 1024))

(define (canceled) : bool
  true)

(define (check-transfer [result : net.NetTransfer] [expected : i64]) : unit
  (test.assert-true
    (and (net.status-ok? result.status) (= result.count expected))
    "whole transfer"))

(define (same? [a : net.SocketAddr] [b : net.SocketAddr]) : bool
  (and
    (= (net.socket-addr-port a) (net.socket-addr-port b))
    (= (net.socket-addr-scope-id a) (net.socket-addr-scope-id b))
    (ip.ip-eq? (& (net.socket-addr-ip a)) (& (net.socket-addr-ip b)))))

(define (checked [r : net.SocketAddrResult]) : net.SocketAddr
  (match r
    [(Address a) a]
    [_ (io.panic "address query")]))

(define (expect-option [result : net.NetOptionResult] [value : i64]) : unit
  (test.assert-i64-eq
    (match result
      [(Option n) n]
      [_ -1])
    value
    "socket option"))

(define (client [packed : i64]) : i64
  (let
    [dst (loopback (/ packed 65536) (% packed 65536))]
    [api (linux.adapter)]
    [bytes (byte_buf.with-capacity 32769)]
    [budget (limits 5000)]
    (set! bytes.len 32769)
    (let
      [i : i64 0]
      (while (< i bytes.len)
        (set! (array-ref bytes.slots i) (cast (% i 251) : u8))
        (+= i 1)))
    (with
      ([stream
          (match (net.tcp-stream-connect api dst budget)
            [(StreamOk s) s]
            [_ (io.panic "connect")])
          net.cleanup-tcp-stream])
      (test.assert-true
        (same? (checked (net.tcp-stream-peer-address! (&mut stream))) dst)
        "peer")
      (expect-option
        (net.tcp-stream-set-option! (&mut stream) (net.UnicastHopLimit) 17)
        17)
      (expect-option
        (net.tcp-stream-get-option! (&mut stream) (net.UnicastHopLimit))
        17)
      (test.assert-true
        (match (net.tcp-stream-take-error! (&mut stream))
          [(NoError) true]
          [_ false])
        "no pending stream error")
      (let
        [src (checked (net.tcp-stream-local-address! (&mut stream)))]
        ;; This port belongs to the connected client and cannot accept a connection.
        (match (net.tcp-stream-connect api src budget)
          [(StreamError failure)
            (test.assert-i64-eq failure.code 111 "connection refused")]
          [(StreamOk s)
            (net.cleanup-tcp-stream s)
            (io.panic "unexpected connection")]))
      (with
        ([other
            (match (net.tcp-stream-duplicate! (&mut stream))
              [(StreamOk s) s]
              [_ (io.panic "dup")])
            net.cleanup-tcp-stream])
        (test.assert-true
          (match (net.tcp-stream-set-option! (&mut stream) (net.NoDelay) 1)
            [(Option n) (= n 1)]
            [_ false])
          "TCP_NODELAY")
        (test.assert-i64-eq
          (match (net.tcp-stream-get-option! (&mut other) (net.NoDelay))
            [(Option n) n]
            [_ -1])
          1
          "shared TCP_NODELAY")
        (test.assert-true
          (net.status-ok? (net.tcp-stream-close! (&mut stream)))
          "close original")
        (check-transfer
          (net.tcp-stream-write-all!
            (&mut other)
            (byte_buf.as-bytes (& bytes))
            0
            32769
            budget)
          32769)
        (test.assert-true
          (net.status-ok?
            (net.tcp-stream-shutdown! (&mut other) (net.ShutdownWrite)))
          "shutdown write")
        (test.assert-true
          (net.status-ok?
            (net.tcp-stream-shutdown! (&mut other) (net.ShutdownWrite)))
          "repeat shutdown")
        (let
          [r
            (net.tcp-stream-try-write!
              (&mut other)
              (byte_buf.as-bytes (& bytes))
              0
              1)]
          (test.assert-true
            (match r.status
              [(Err failure) (= failure.code 32)]
              [_ false])
            "EPIPE without SIGPIPE"))
        (check-transfer
          (net.tcp-stream-read-exact!
            (&mut other)
            (byte_buf.as-mut-bytes (&mut bytes))
            0
            32769
            budget)
          32769)
        (let
          [i : i64 0]
          (while (< i bytes.len)
            (test.assert-i64-eq
              (cast (array-ref bytes.slots i) : i64)
              (- 250 (% i 251))
              "echo data")
            (+= i 1)))))
    42))

(define (exchange [family : i64]) : unit
  (let
    [api (linux.adapter)]
    [budget (limits 5000)]
    [bytes (byte_buf.with-capacity 32769)]
    (set! bytes.len 32769)
    (with
      ([listener
          (match (net.tcp-listener-bind api (loopback family 0) budget)
            [(ListenerOk l) l]
            [_ (io.panic "listen")])
          net.cleanup-tcp-listener])
      (let
        [local (checked (net.tcp-listener-local-address! (&mut listener)))]
        [port (net.socket-addr-port local)]
        (test.assert-true
          (and (> port 0) (same? local (loopback family port)))
          "dynamic port")
        (expect-option
          (net.tcp-listener-set-option!
            (&mut listener)
            (net.UnicastHopLimit)
            23)
          23)
        (expect-option
          (net.tcp-listener-get-option! (&mut listener) (net.UnicastHopLimit))
          23)
        (test.assert-true
          (match (net.tcp-listener-take-error! (&mut listener))
            [(NoError) true]
            [_ false])
          "no pending listener error")
        (match (net.tcp-listener-bind api local budget)
          [(ListenerError failure)
            (test.assert-i64-eq failure.code 98 "address in use")]
          [(ListenerOk l)
            (net.cleanup-tcp-listener l)
            (io.panic "duplicate bind")])
        (match (net.tcp-listener-accept! (&mut listener) (limits 10))
          [(AcceptError failure)
            (test.assert-true
              (match failure.kind
                [(TimedOut) true]
                [_ false])
              "accept deadline")]
          [(AcceptOk s _)
            (net.cleanup-tcp-stream s)
            (io.panic "unexpected child")])
        (match (net.tcp-listener-accept!
          (&mut listener)
          (net.NetLimits budget.deadline canceled budget.work))
          [(AcceptError failure)
            (test.assert-true
              (match failure.kind
                [(Canceled) true]
                [_ false])
              "accept cancellation")]
          [(AcceptOk s _)
            (net.cleanup-tcp-stream s)
            (io.panic "canceled accept returned a stream")])
        (match (unsafe
          (thread.spawn client (+ (* family 65536) port)))
          [(ThreadSpawnErr _) (io.panic "spawn")]
          [(ThreadSpawnOk worker)
            (match (net.tcp-listener-accept! (&mut listener) budget)
              [(AcceptError _) (io.panic "accept")]
              [(AcceptOk stream peer)
                (with
                  ([child stream net.cleanup-tcp-stream])
                  (test.assert-true
                    (same?
                      peer
                      (checked (net.tcp-stream-peer-address! (&mut child))))
                    "accept address")
                  (test.assert-true
                    (same?
                      local
                      (checked (net.tcp-stream-local-address! (&mut child))))
                    "accepted local address")
                  (let
                    [peek
                      (net.tcp-stream-peek!
                        (&mut child)
                        (byte_buf.as-mut-bytes (&mut bytes))
                        0
                        1
                        budget)]
                    (test.assert-true
                      (and (net.status-ok? peek.status) (= peek.count 1))
                      "peek"))
                  (check-transfer
                    (net.tcp-stream-read-exact!
                      (&mut child)
                      (byte_buf.as-mut-bytes (&mut bytes))
                      0
                      32769
                      budget)
                    32769)
                  (let
                    [i : i64 0]
                    (while (< i bytes.len)
                      (set!
                        (array-ref bytes.slots i)
                        (- (cast 250 : u8) (array-ref bytes.slots i)))
                      (+= i 1)))
                  (let
                    [r
                      (net.tcp-stream-read!
                        (&mut child)
                        (byte_buf.as-mut-bytes (&mut bytes))
                        0
                        1
                        budget)]
                    (test.assert-true
                      (and (net.status-ok? r.status) r.eof? (= r.count 0))
                      "EOF"))
                  (check-transfer
                    (net.tcp-stream-write-all!
                      (&mut child)
                      (byte_buf.as-bytes (& bytes))
                      0
                      32769
                      budget)
                    32769))])
            (test.assert-i64-eq
              (thread.join-result-value-or
                (unsafe
                  (thread.join worker))
                -1)
              42
              "join echo client")])))))

(define (main) : i64
  (exchange 4)
  (exchange 6)
  42)