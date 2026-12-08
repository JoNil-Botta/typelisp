;# Installed-compiler UDP loopback over the embedded stdlib: one datagram.
(import stdlib.byte_buf)
(import stdlib.net)
(import stdlib.net.ip)
(cfg (not windows) (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))

(define (main) : i64
  (let
    [limits
      (net.NetLimits
        (net.Deadline (+ (sockets.now-ms 0) 10000))
        net.never-canceled
        1024)]
    [loopback (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))]
    (match (net.udp-bind (sockets.adapter) loopback limits)
      [(UdpError _) 1]
      [(UdpOk first)
        (with
          ([sender first net.cleanup-udp-socket])
          (match (net.udp-bind (sockets.adapter) loopback limits)
            [(UdpError _) 2]
            [(UdpOk second)
              (with
                ([receiver second net.cleanup-udp-socket])
                (match (net.udp-local-address! (&mut receiver))
                  [(AddressError _) 3]
                  [(Address destination)
                    (let
                      [sent
                        (net.udp-send-to!
                          (&mut sender)
                          (byte_buf.str-as-bytes "*")
                          0
                          1
                          destination
                          limits)]
                      [buf (byte_buf.with-capacity 1)]
                      (unless
                        (and (= sent.count 1) (net.status-ok? sent.status))
                        (return 4))
                      (set! buf.len 1)
                      (let
                        [got
                          (net.udp-receive-from!
                            (&mut receiver)
                            (byte_buf.as-mut-bytes (&mut buf))
                            0
                            1
                            limits)]
                        (if (and (= got.count 1) (net.status-ok? got.status))
                          (cast (byte_buf.ref (& buf) 0) : i64)
                          5)))]))]))])))