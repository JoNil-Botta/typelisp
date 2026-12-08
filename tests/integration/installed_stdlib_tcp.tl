;# Installed-compiler TCP loopback over the embedded stdlib: one byte each way.
(import stdlib.byte_buf)
(import stdlib.net)
(import stdlib.net.ip)
(cfg (not windows) (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))

(define (read-byte [stream : (&mut net.TcpStream)] [limits : net.NetLimits]) : i64
  (let
    [buf (byte_buf.with-capacity 1)]
    (set! buf.len 1)
    (let
      [read
        (net.tcp-stream-read-exact!
          stream
          (byte_buf.as-mut-bytes (&mut buf))
          0
          1
          limits)]
      (if (and (= read.count 1) (net.status-ok? read.status))
        (cast (byte_buf.ref (& buf) 0) : i64)
        -1))))

(define (write-byte
  [stream : (&mut net.TcpStream)]
  [text : (& text str)]
  [limits : net.NetLimits]) : bool
  (let
    [sent
      (net.tcp-stream-write-all! stream (byte_buf.str-as-bytes text) 0 1 limits)]
    (and (= sent.count 1) (net.status-ok? sent.status))))

(define (main) : i64
  (let
    [limits
      (net.NetLimits
        (net.Deadline (+ (sockets.now-ms 0) 10000))
        net.never-canceled
        1024)]
    [loopback (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))]
    (match (net.tcp-listener-bind (sockets.adapter) loopback limits)
      [(ListenerError _) 1]
      [(ListenerOk socket)
        (with
          ([listener socket net.cleanup-tcp-listener])
          (match (net.tcp-listener-local-address! (&mut listener))
            [(AddressError _) 2]
            [(Address endpoint)
              (match (net.tcp-stream-connect (sockets.adapter) endpoint limits)
                [(StreamError _) 3]
                [(StreamOk client)
                  (with
                    ([outbound client net.cleanup-tcp-stream])
                    (unless (write-byte (&mut outbound) "T" limits) (return 4))
                    (match (net.tcp-listener-accept! (&mut listener) limits)
                      [(AcceptError _) 5]
                      [(AcceptOk peer _)
                        (with
                          ([inbound peer net.cleanup-tcp-stream])
                          (unless
                            (= (read-byte (&mut inbound) limits) 84)
                            (return 6))
                          (unless
                            (write-byte (&mut inbound) "*" limits)
                            (return 7))
                          (read-byte (&mut outbound) limits))]))])]))])))