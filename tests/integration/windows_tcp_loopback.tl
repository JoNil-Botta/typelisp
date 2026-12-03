;# One listening owner on a kernel-assigned port and one joined echo client.
(import stdlib.net)
(import stdlib.net_windows as windows)
(cfg windows (import stdlib.net_windows_winsock as ws))
(cfg windows (import stdlib.net_windows_socket as core))
(cfg windows (import stdlib.net_windows_tcp as tcp))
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
  (net.NetLimits
    (net.Deadline (+ (windows.now-ms 0) ms))
    net.never-canceled
    1024))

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
    [api (windows.adapter)]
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
            (test.assert-i64-eq failure.code 10061 "connection refused")]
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
              [(Err failure) (= failure.code 10058)]
              [_ false])
            "send after shutdown"))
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

(define cancel-at : i64
  0)

(define (accept-canceled?) : bool
  (>= (windows.now-ms 0) cancel-at))

;; Use a separate native peer so only the fixture can request an abortive close.
(cfg
  windows
  (define (reset-peer!
    [listener : (&mut net.TcpListener)]
    [address : net.SocketAddr]) : unit
    (with
      ([lease
          (match (ws.winsock-acquire)
            [(WinsockAcquired l) l]
            [_ (io.panic "reset peer lease")])
          ws.cleanup-winsock-lease])
      (let
        [table
          (match (unsafe
            (ws.winsock-table-for-lease (& lease)))
            [(WinsockTableOk t) t]
            [_ (io.panic "reset peer table")])]
        [family (net.address-family address)]
        [socket
          (match (unsafe
            (ws.winsock-create-socket-with-lease
              (& lease)
              (if (= family 4)
                2
                23)
              1
              6
              (ptr-null : (MutPtr ws.WinsockProtocolInfoW))
              (cast 0 : u32)
              (cast 129 : u32)))
            [(WinsockSocketOk s) s]
            [_ (io.panic "reset peer socket")])]
        [linger : (Array u16 2) (array (cast 1 : u16) (cast 0 : u16))]
        [req (net.request (net.Create) (net.Stream) 0)]
        [calls : i64 0]
        [api (windows.adapter)]
        (set! req.limits (limits 5000))
        (set! req.address address)
        (test.assert-true
          (net.status-ok?
            (unsafe
              (core.prepare-socket api table socket req (&mut calls))))
          "nonblocking reset peer")
        (test.assert-i64-eq
          (cast
            (unsafe
              (table.set-option
                socket
                65535
                128
                (ptr-cast (ptr-addr-of linger) : (Ptr u8))
                4))
            : i64)
          0
          "SO_LINGER for abortive peer")
        (test.assert-true
          (net.status-ok?
            (unsafe
              (tcp.connect
                api
                req
                (&mut calls)
                table
                socket
                (core.encode address)
                family)))
          "connect reset peer")
        (with
          ([child
              (match (net.tcp-listener-accept! listener req.limits)
                [(AcceptOk s _) s]
                [_ (io.panic "reuse listener after cancellation")])
              net.cleanup-tcp-stream])
          (test.assert-i64-eq
            (cast
              (unsafe
                (table.close socket))
              : i64)
            0
            "abort peer")
          (let
            [buf (byte_buf.with-capacity 1)]
            (set! buf.len 1)
            (let
              [r
                (net.tcp-stream-read!
                  (&mut child)
                  (byte_buf.as-mut-bytes (&mut buf))
                  0
                  1
                  req.limits)]
              (test.assert-true
                (and
                  (= r.count 0)
                  (not r.eof?)
                  (match r.status
                    [(Err e)
                      (and
                        (= e.code 10054)
                        (match e.kind
                          [(ConnectionReset) true]
                          [_ false])
                        (match e.domain
                          [(WindowsWsa) true]
                          [_ false]))]
                    [_ false]))
                "abortive peer reports WSAECONNRESET"))))))))

(define (exchange [family : i64]) : unit
  (let
    [api (windows.adapter)]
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
            (test.assert-i64-eq failure.code 10048 "address in use")]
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
        (set! cancel-at (+ (windows.now-ms 0) 50))
        (match (net.tcp-listener-accept!
          (&mut listener)
          (net.NetLimits
            (net.Deadline (+ cancel-at 5000))
            accept-canceled?
            1024))
          [(AcceptError e)
            (test.assert-true
              (match e.kind
                [(Canceled) true]
                [_ false])
              "canceled loopback accept")]
          [(AcceptOk s _)
            (net.cleanup-tcp-stream s)
            (io.panic "unexpected peer")])
        (cfg windows (reset-peer! (&mut listener) local) unit)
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