(import stdlib.net)
(import stdlib.net_linux as linux)
(import stdlib.net.ip)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.test)

(define (limits [ms : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline (+ (linux.now-ms 0) ms)) net.never-canceled 64))

(define (cancel) : bool
  true)

(define (socket [adapter : net.NetAdapter] [local : net.SocketAddr]) : net.UdpSocket
  (match (net.udp-bind adapter local (limits 1000))
    [(UdpOk s) s]
    [_ (io.panic "loopback bind")]))

(define (address [s : (&mut net.UdpSocket)]) : net.SocketAddr
  (match (net.udp-local-address! s)
    [(Address a) a]
    [_ (io.panic "getsockname")]))

(define (duplicate [s : (&mut net.UdpSocket)]) : net.UdpSocket
  (match (net.udp-duplicate! s)
    [(UdpOk other) other]
    [_ (io.panic "fcntl duplicate")]))

(define (packet [r : net.NetIoResult] [count : i64] [trunc : bool]) : unit
  (test.assert-true
    (and
      (net.status-ok? r.status)
      (= r.count count)
      (= r.truncated? trunc)
      (not r.eof?))
    "datagram count/flags"))

(define (same-address? [a : net.SocketAddr] [b : net.SocketAddr]) : bool
  (and
    (= (net.socket-addr-port a) (net.socket-addr-port b))
    (= (net.socket-addr-scope-id a) (net.socket-addr-scope-id b))
    (ip.ip-eq? (& (net.socket-addr-ip a)) (& (net.socket-addr-ip b)))))

(define (exchange [local : net.SocketAddr]) : unit
  (let
    [adapter (linux.adapter)]
    [data (byte_buf.with-capacity 65507)]
    [out (byte_buf.with-capacity 65507)]
    (set! data.len 65507)
    (set! out.len 65507)
    (set! (array-ref data.slots 0) 211)
    (set! (array-ref data.slots 65506) 13)
    (with
      ([a (socket adapter local) net.cleanup-udp-socket])
      (with
        ([b (socket adapter local) net.cleanup-udp-socket])
        (let
          [src (address (&mut a))]
          [dst (address (&mut b))]
          (test.assert-true
            (and
              (> (net.socket-addr-port src) 0)
              (> (net.socket-addr-port dst) 0))
            "ephemeral ports")
          (packet
            (net.udp-send-to!
              (&mut a)
              (byte_buf.as-bytes (& data))
              0
              0
              dst
              (limits 1000))
            0
            false)
          (let
            [r
              (net.udp-receive-from!
                (&mut b)
                (byte_buf.as-mut-bytes (&mut out))
                0
                0
                (limits 1000))]
            (packet r 0 false)
            (test.assert-true
              (match r.peer
                [(Peer peer) (same-address? src peer)]
                [_ false])
              "empty packet sender"))
          (packet
            (net.udp-send-to!
              (&mut a)
              (byte_buf.as-bytes (& data))
              0
              65507
              dst
              (limits 1000))
            65507
            false)
          (with
            ([other (duplicate (&mut b)) net.cleanup-udp-socket])
            (packet
              (net.udp-peek-from!
                (&mut other)
                (byte_buf.as-mut-bytes (&mut out))
                0
                0
                (limits 1000))
              0
              true)
            (packet
              (net.udp-peek-from!
                (&mut b)
                (byte_buf.as-mut-bytes (&mut out))
                0
                1
                (limits 1000))
              1
              true)
            (packet
              (net.udp-receive-from!
                (&mut other)
                (byte_buf.as-mut-bytes (&mut out))
                0
                65507
                (limits 1000))
              65507
              false)
            (test.assert-true
              (and
                (= (array-ref out.slots 0) 211)
                (= (array-ref out.slots 65506) 13))
              "payload")
            (packet
              (net.udp-send-to!
                (&mut a)
                (byte_buf.as-bytes (& data))
                0
                4
                dst
                (limits 1000))
              4
              false)
            (packet
              (net.udp-receive-from!
                (&mut b)
                (byte_buf.as-mut-bytes (&mut out))
                0
                0
                (limits 1000))
              0
              true)
            (test.assert-true
              (net.status-ok? (net.udp-connect! (&mut other) src (limits 1000)))
              "connect duplicate")
            (test.assert-true
              (match (net.udp-peer-address! (&mut b))
                [(Address peer) (same-address? peer src)]
                [_ false])
              "shared peer")
            (match (net.udp-set-option! (&mut other) (net.UnicastHopLimit) 17)
              [(Option n) (test.assert-i64-eq n 17 "set hop limit")]
              [_ (io.panic "setsockopt")])
            (match (net.udp-get-option! (&mut b) (net.UnicastHopLimit))
              [(Option n) (test.assert-i64-eq n 17 "shared hop limit")]
              [_ (io.panic "getsockopt")])
            (when
              (= (net.address-family local) 4)
              (test.assert-true
                (match (net.udp-set-option! (&mut other) (net.Broadcast) 1)
                  [(Option 1) true]
                  [_ false])
                "set broadcast")
              (test.assert-true
                (match (net.udp-get-option! (&mut b) (net.Broadcast))
                  [(Option 1) true]
                  [_ false])
                "shared broadcast"))
            (test.assert-true
              (net.status-ok? (net.udp-close! (&mut other)))
              "independent close"))
          (test.assert-true
            (net.status-ok? (net.udp-connect! (&mut a) dst (limits 1000)))
            "connect sender")
          (packet
            (net.udp-send!
              (&mut a)
              (byte_buf.as-bytes (& data))
              0
              1
              (limits 1000))
            1
            false)
          (packet
            (net.udp-peek!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1
              (limits 1000))
            1
            false)
          (packet
            (net.udp-receive!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1
              (limits 1000))
            1
            false)
          (test.assert-true
            (match (net.udp-try-receive!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1).status
              [(Err failure)
                (match failure.kind
                  [(WouldBlock) true]
                  [_ false])]
              [_ false])
            "empty queue")
          (test.assert-true
            (match (net.udp-receive!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1
              (limits 10)).status
              [(Err failure)
                (match failure.kind
                  [(TimedOut) true]
                  [_ false])]
              [_ false])
            "finite timeout")
          (test.assert-true
            (match (net.udp-receive!
              (&mut b)
              (byte_buf.as-mut-bytes (&mut out))
              0
              1
              (net.NetLimits (net.NoDeadline) cancel 8)).status
              [(Err failure)
                (match failure.kind
                  [(Canceled) true]
                  [_ false])]
              [_ false])
            "cancel before receive")
          (with
            ([c (socket adapter local) net.cleanup-udp-socket])
            (test.assert-true
              (net.status-ok?
                (net.udp-connect! (&mut b) (address (&mut c)) (limits 1000)))
              "replace peer")
            (packet
              (net.udp-send!
                (&mut a)
                (byte_buf.as-bytes (& data))
                0
                1
                (limits 1000))
              1
              false)
            (packet
              (net.udp-send-to!
                (&mut c)
                (byte_buf.as-bytes (& data))
                65506
                1
                dst
                (limits 1000))
              1
              false)
            (packet
              (net.udp-receive!
                (&mut b)
                (byte_buf.as-mut-bytes (&mut out))
                0
                1
                (limits 1000))
              1
              false)
            (test.assert-true
              (= (array-ref out.slots 0) 13)
              "reconnect filters old sender")))))))

(define (main) : i64
  (exchange (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)))
  (exchange (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 0 0)))
  42)