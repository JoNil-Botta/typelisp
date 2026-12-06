(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.net_windows_udp as udp)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.test)

(define (limits) : net.NetLimits
  (let
    [now : i64 (udp.now-ms 0)]
    (test.assert-true (>= now 0) "monotonic clock")
    (net.NetLimits (net.Deadline (+ now 2000)) net.never-canceled 256)))

(define (open-socket [address : net.SocketAddr]) : net.UdpSocket
  (match (net.udp-bind (udp.adapter) address (limits))
    [(UdpOk socket) socket]
    [(UdpError e)
      (io.print-error (& (string.int->string e.code)))
      (io.panic "udp-bind")]))

(define (local [socket : (&mut net.UdpSocket)]) : net.SocketAddr
  (match (net.udp-local-address! socket)
    [(Address address)
      (test.assert-true (> (net.socket-addr-port address) 0) "dynamic port")
      address]
    [_ (io.panic "getsockname")]))

(define (duplicate [socket : (&mut net.UdpSocket)]) : net.UdpSocket
  (match (net.udp-duplicate! socket)
    [(UdpOk copy) copy]
    [(UdpError _) (io.panic "udp-duplicate")]))

(define (packet [result : net.NetIoResult] [count : i64] [truncated? : bool]) : unit
  (match result.status
    [(Err e)
      (io.print-error (& (string.int->string e.code)))
      (io.panic "unexpected UDP error")]
    [_ unit])
  (test.assert-i64-eq result.count count "UDP supplied prefix")
  (test.assert-true (= result.truncated? truncated?) "UDP truncation")
  (test.assert-true (not result.eof?) "datagram is never EOF"))

(define (canceled) : bool
  true)

(define (construction-failures
  [address : net.SocketAddr]
  [occupied : net.SocketAddr]) : unit
  (match (net.udp-bind (udp.adapter) occupied (limits))
    [(UdpOk unexpected)
      (net.cleanup-udp-socket unexpected)
      (io.panic "duplicate bind succeeded")]
    [(UdpError e)
      (match e.kind
        [(AddressInUse) unit]
        [_ (io.panic "bind error lost during cleanup")])])
  (let
    [work : i64 0]
    [need : i64
      (if (= (net.address-family address) 4)
        5
        6)]
    (while (< work need)
      (match (net.udp-bind
        (udp.adapter)
        address
        (net.NetLimits (net.NoDeadline) net.never-canceled work))
        [(UdpOk unexpected)
          (net.cleanup-udp-socket unexpected)
          (io.panic "construction exceeded budget")]
        [(UdpError e)
          (match e.kind
            [(WorkExhausted) unit]
            [_ (io.panic "wrong setup error")])])
      (+= work 1))))

(define (large-packet
  [sender : (&mut net.UdpSocket)]
  [receiver : (&mut net.UdpSocket)]
  [dst : net.SocketAddr]) : unit
  (let
    [n : i64 net.datagram-max]
    [data : buf.ByteBuf (buf.ByteBuf (__tl_make-array u8 (+ n 1)) (+ n 1))]
    [out : buf.ByteBuf (buf.ByteBuf (__tl_make-array u8 (+ n 1)) (+ n 1))]
    (set! (array-ref data.slots (- n 1)) 211)
    (match (net.udp-try-send-to! sender (buf.as-bytes (& data)) 0 (+ n 1) dst).status
      [(Err e)
        (match e.kind
          [(InvalidRange) unit]
          [_ (io.panic "large send error")])]
      [_ (io.panic "oversized send")])
    (match (net.udp-try-receive-from!
      receiver
      (buf.as-mut-bytes (&mut out))
      0
      (+ n 1)).status
      [(Err e)
        (match e.kind
          [(InvalidRange) unit]
          [_ (io.panic "large view error")])]
      [_ (io.panic "oversized receive view")])
    (packet
      (net.udp-send-to! sender (buf.as-bytes (& data)) 0 n dst (limits))
      n
      false)
    (packet
      (net.udp-peek-from!
        receiver
        (buf.as-mut-bytes (&mut out))
        0
        (- n 1)
        (limits))
      (- n 1)
      true)
    (packet
      (net.udp-receive-from!
        receiver
        (buf.as-mut-bytes (&mut out))
        0
        n
        (limits))
      n
      false)
    (test.assert-i64-eq
      (cast (buf.ref (& out) (- n 1)) : i64)
      211
      "last datagram byte")))

(define (exercise [address : net.SocketAddr]) : unit
  (with
    ([a (open-socket address) net.cleanup-udp-socket]
      [b (open-socket address) net.cleanup-udp-socket])
    (let
      [dst : net.SocketAddr (local (&mut b))]
      [src : net.SocketAddr (local (&mut a))]
      [data : buf.ByteBuf (buf.push (buf.new) (cast 231 : u8))]
      [out : buf.ByteBuf (buf.push (buf.new) (cast 0 : u8))]
      (construction-failures address dst)
      (large-packet (&mut a) (&mut b) dst)
      (match (net.udp-try-send! (&mut a) (buf.as-bytes (& data)) 0 0).status
        [(Err e)
          (match e.kind
            [(NotConnected) unit]
            [_ (io.panic "unconnected send error")])]
        [_ (io.panic "unconnected send")])
      (match (net.udp-receive-from!
        (&mut b)
        (buf.as-mut-bytes (&mut out))
        0
        1
        (net.NetLimits (net.NoDeadline) canceled 10)).status
        [(Err e)
          (match e.kind
            [(Canceled) unit]
            [_ (io.panic "cancel error")])]
        [_ (io.panic "canceled read")])
      (when
        (= (net.address-family address) 4)
        (match (net.udp-set-option! (&mut a) (net.Broadcast) 1)
          [(Option 1) unit]
          [_ (io.panic "set broadcast")])
        (match (net.udp-get-option! (&mut a) (net.Broadcast))
          [(Option 1) unit]
          [_ (io.panic "get broadcast")]))
      (packet
        (net.udp-send-to! (&mut a) (buf.as-bytes (& data)) 0 0 dst (limits))
        0
        false)
      (packet
        (net.udp-receive-from!
          (&mut b)
          (buf.as-mut-bytes (&mut out))
          0
          0
          (limits))
        0
        false)
      (packet
        (net.udp-send-to! (&mut a) (buf.as-bytes (& data)) 0 1 dst (limits))
        1
        false)
      (packet
        (net.udp-peek-from! (&mut b) (buf.as-mut-bytes (&mut out)) 0 0 (limits))
        0
        true)
      (let
        [peek : net.NetIoResult
          (net.udp-peek-from!
            (&mut b)
            (buf.as-mut-bytes (&mut out))
            0
            1
            (limits))]
        (packet peek 1 false)
        (match peek.peer
          [(Peer peer)
            (test.assert-i64-eq
              (net.socket-addr-port peer)
              (net.socket-addr-port src)
              "peek peer")]
          [_ (io.panic "missing peer")]))
      (test.assert-i64-eq (cast (buf.ref (& out) 0) : i64) 231 "peeked byte")
      (with
        ([copy (duplicate (&mut b)) net.cleanup-udp-socket])
        (packet
          (net.udp-receive-from!
            (&mut copy)
            (buf.as-mut-bytes (&mut out))
            0
            0
            (limits))
          0
          true)
        (test.assert-true
          (net.status-ok? (net.udp-connect! (&mut b) src (limits)))
          "connect shared receiver")
        (test.assert-true
          (net.status-ok? (net.udp-connect! (&mut a) dst (limits)))
          "connect sender")
        (test.assert-true
          (net.status-ok? (net.udp-close! (&mut b)))
          "close original")
        (packet
          (net.udp-send! (&mut a) (buf.as-bytes (& data)) 0 1 (limits))
          1
          false)
        (packet
          (net.udp-peek! (&mut copy) (buf.as-mut-bytes (&mut out)) 0 0 (limits))
          0
          true)
        (packet
          (net.udp-peek! (&mut copy) (buf.as-mut-bytes (&mut out)) 0 1 (limits))
          1
          false)
        (packet
          (net.udp-receive!
            (&mut copy)
            (buf.as-mut-bytes (&mut out))
            0
            1
            (limits))
          1
          false)
        (match (net.udp-try-peek-from!
          (&mut copy)
          (buf.as-mut-bytes (&mut out))
          0
          1).status
          [(Err e)
            (match e.kind
              [(AlreadyConnected) unit]
              [_ (io.panic "connected peek-from error")])]
          [_ (io.panic "connected peek-from")])
        (with
          ([other (open-socket address) net.cleanup-udp-socket])
          (let
            [other-src : net.SocketAddr (local (&mut other))]
            (test.assert-true
              (net.status-ok? (net.udp-connect! (&mut copy) other-src (limits)))
              "reconnect")
            (match (net.udp-peer-address! (&mut copy))
              [(Address peer)
                (test.assert-i64-eq
                  (net.socket-addr-port peer)
                  (net.socket-addr-port other-src)
                  "new peer")]
              [_ (io.panic "reconnect peer")])
            (packet
              (net.udp-send! (&mut a) (buf.as-bytes (& data)) 0 0 (limits))
              0
              false)
            (packet
              (net.udp-send-to!
                (&mut other)
                (buf.as-bytes (& data))
                0
                1
                dst
                (limits))
              1
              false)
            (packet
              (net.udp-receive!
                (&mut copy)
                (buf.as-mut-bytes (&mut out))
                0
                1
                (limits))
              1
              false)))
        (match (net.udp-take-error! (&mut copy))
          [(NoError) unit]
          [_ (io.panic "pending error")])
        (match (net.udp-set-option! (&mut copy) (net.UnicastHopLimit) 42)
          [(Option 42) unit]
          [_ (io.panic "set hop limit")])
        (match (net.udp-get-option! (&mut copy) (net.UnicastHopLimit))
          [(Option 42) unit]
          [_ (io.panic "get hop limit")])
        (let
          [expired : net.NetLimits
            (net.NetLimits
              (net.Deadline (+ (udp.now-ms 0) 20))
              net.never-canceled
              32)]
          (match (net.udp-receive!
            (&mut copy)
            (buf.as-mut-bytes (&mut out))
            0
            1
            expired).status
            [(Err e)
              (match e.kind
                [(TimedOut) unit]
                [_ (io.panic "wrong deadline error")])]
            [_ (io.panic "read deadline")]))))))

(define (create-token [adapter : net.NetAdapter] [endpoint : net.SocketAddr]) : i64
  (let
    [req : net.NetRequest (net.request (net.Create) (net.Datagram) -1)]
    (set! req.address endpoint)
    (set! req.limits (limits))
    (let
      [reply : net.NetReply (adapter.dispatch adapter.context req (buf.new))]
      (test.assert-i64-eq reply.calls 5 "IPv4 setup calls")
      (match reply.step
        [(Created token) token]
        [_ (io.panic "create token")]))))

(define (registry-reuse [endpoint : net.SocketAddr]) : unit
  (let
    [adapter : net.NetAdapter (udp.adapter)]
    [first : i64 (create-token adapter endpoint)]
    [close : net.NetRequest (net.request (net.Close) (net.Datagram) first)]
    (match (adapter.dispatch 0 close (buf.new)).step
      [(Complete) unit]
      [_ (io.panic "initial close")])
    (let
      [second : i64 (create-token adapter endpoint)]
      (test.assert-true (!= first second) "fresh generation")
      (match (adapter.dispatch 0 close (buf.new)).step
        [(Failed e)
          (match e.kind
            [(Closed) unit]
            [_ (io.panic "stale close error")])]
        [_ (io.panic "stale close succeeded")])
      (set! close.token second)
      (match (adapter.dispatch 0 close (buf.new)).step
        [(Complete) unit]
        [_ (io.panic "replacement close")]))))

(define (main) : i64
  (registry-reuse (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)))
  (exercise (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)))
  (exercise (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 0 0)))
  42)