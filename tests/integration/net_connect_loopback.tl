;# Native resolve-and-connect checks for a DNS peer answering connect.test.
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.connect)
(import stdlib.net.ip)
(cfg (not windows) (import stdlib.net.resolver_linux as native))
(cfg windows (import stdlib.net.resolver_windows as native))
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)

(define (loopback [family : i64] [port : i64]) : net.SocketAddr
  (if (= family 4)
    (V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port))
    (V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) port 0))))

(define (dial!
  [state : (&mut native.Resolver)]
  [port : i64]
  [family : policy.FamilyPolicy]
  [deadline : i64]
  [cap : i64]) : connect.Result
  (native.resolve-and-connect!
    state
    "connect.test."
    (cast port : u16)
    (connect.Request family deadline 1024 cap)
    net.never-canceled))

(define (address [result : net.SocketAddrResult]) : net.SocketAddr
  (match result
    [(Address endpoint) endpoint]
    [_ (io.panic "socket address")]))

(define (winner [result : connect.Result] [expected : net.SocketAddr]) : net.TcpStream
  (match result
    [(Connected stream endpoint)
      (let
        [peer (address (net.tcp-stream-peer-address! (&mut stream)))]
        (unless
          (and
            (query.endpoint-equal? endpoint expected)
            (query.endpoint-equal? peer expected))
          (io.panic "connected endpoint and kernel peer must match listener")))
      stream]
    [_ (io.panic "native resolve-and-connect")]))

(define (send! [stream : (&mut net.TcpStream)] [limits : net.NetLimits]) : unit
  (let
    [marker (byte_buf.str-as-bytes "K")]
    [sent (net.tcp-stream-write-all! stream marker 0 1 limits)]
    (unless
      (and (= sent.count 1) (net.status-ok? sent.status))
      (io.panic "send marker"))))

; The connected owner left scope before accept. The queued peer must see the
; byte followed by EOF, including when the client connected on its second try.
(define (receive! [listener : (&mut net.TcpListener)] [limits : net.NetLimits]) : unit
  (match (net.tcp-listener-accept! listener limits)
    [(AcceptOk socket _)
      (with
        ([stream socket net.cleanup-tcp-stream])
        (let
          [buf (byte_buf.with-capacity 1)]
          (set! buf.len 1)
          (let
            [read
              (net.tcp-stream-read-exact!
                (&mut stream)
                (byte_buf.as-mut-bytes (&mut buf))
                0
                1
                limits)]
            (unless
              (and
                (= read.count 1)
                (net.status-ok? read.status)
                (= (byte_buf.ref (& buf) 0) 75))
              (io.panic "receive marker")))
          (let
            [end
              (net.tcp-stream-read!
                (&mut stream)
                (byte_buf.as-mut-bytes (&mut buf))
                0
                1
                limits)]
            (unless
              (and (net.status-ok? end.status) (= end.count 0) end.eof?)
              (io.panic "winner did not close")))))]
    [_ (io.panic "accept connected peer")]))

; Linux accepts an unspecified destination and reports its loopback peer.
(cfg
  linux
  (define (wildcard!
    [state : (&mut native.Resolver)]
    [listener : (&mut net.TcpListener)]
    [endpoint : net.SocketAddr]
    [deadline : i64]
    [limits : net.NetLimits]) : unit
    (let
      [ipv4? : bool (= (net.address-family endpoint) 4)]
      (with
        ([stream
            (winner
              (native.resolve-and-connect!
                state
                (if ipv4?
                  "0.0.0.0"
                  "::")
                (cast (net.socket-addr-port endpoint) : u16)
                (connect.Request
                  (if ipv4?
                    (OnlyV4)
                    (OnlyV6))
                  deadline
                  1024
                  1)
                net.never-canceled)
              endpoint)
            net.cleanup-tcp-stream])
        (send! (&mut stream) limits))
      (receive! listener limits))))

; The IPv4 client owns 127.0.0.1:port without listening there. Binding ::1
; to that port gives a deterministic refusal followed by an IPv6 listener.
(define (fallback!
  [state : (&mut native.Resolver)]
  [adapter : net.NetAdapter]
  [port : i64]
  [deadline : i64]
  [limits : net.NetLimits]) : bool
  (let
    [endpoint (loopback 6 port)]
    (match (net.tcp-listener-bind adapter endpoint limits)
      [(ListenerError e)
        (if (= e.kind (AddressInUse))
          false
          (io.panic "IPv6 loopback listener"))]
      [(ListenerOk socket)
        (with
          ([listener socket net.cleanup-tcp-listener])
          (match (dial! state port (V4ThenV6) deadline 1)
            [(Stopped (AddressCap) log)
              (unless
                (= log.count 1)
                (io.panic "expected one attempted address"))
              (match log.first-v4
                [(Failed (ConnectionRefused)) unit]
                [_ (io.panic "IPv4 must refuse")])]
            [_ (io.panic "first candidate unexpectedly connected")])
          (with
            ([stream
                (winner (dial! state port (V4ThenV6) deadline 2) endpoint)
                net.cleanup-tcp-stream])
            (send! (&mut stream) limits))
          (receive! (&mut listener) limits)
          (cfg linux (wildcard! state (&mut listener) endpoint deadline limits))
          true)])))

(define (exercise!
  [state : (&mut native.Resolver)]
  [adapter : net.NetAdapter]
  [deadline : i64]) : unit
  (let
    [limits (net.NetLimits (Deadline deadline) net.never-canceled 1024)]
    (match (net.tcp-listener-bind adapter (loopback 4 0) limits)
      [(ListenerError _) (io.panic "IPv4 loopback listener")]
      [(ListenerOk socket)
        (with
          ([listener socket net.cleanup-tcp-listener])
          (let
            [endpoint
              (address (net.tcp-listener-local-address! (&mut listener)))]
            [port (net.socket-addr-port endpoint)]
            (cfg
              linux
              (wildcard! state (&mut listener) endpoint deadline limits))
            (for [_attempt (iterator.range 0 8)]
              (let
                [done
                  (with
                    ([stream
                        (winner (dial! state port (OnlyV4) deadline 1) endpoint)
                        net.cleanup-tcp-stream])
                    (send! (&mut stream) limits)
                    (let
                      [local
                        (address (net.tcp-stream-local-address! (&mut stream)))]
                      (fallback!
                        state
                        adapter
                        (net.socket-addr-port local)
                        deadline
                        limits)))]
                (receive! (&mut listener) limits)
                (when done (return unit))))
            (io.panic "could not reserve a port for both families")))])))