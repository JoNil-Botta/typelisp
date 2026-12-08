;# Installed-compiler DNS over the embedded stdlib: a hosts answer and a
;# numeric resolve-and-connect to a loopback listener, with no network peer.
(import stdlib.byte_buf)
(import stdlib.net)
(import stdlib.net.connect)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as policy)
(cfg (not windows) (import stdlib.net.resolver_linux as native))
(cfg windows (import stdlib.net.resolver_windows as native))
(cfg (not windows) (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))

(define (snapshot) : config.ResolverConfigResult
  (let
    [servers (array (config.Nameserver (ip.V4 (ip.ipv4 127 0 0 1)) 53 0))]
    [suffixes (array "test.")]
    (config.from-explicit
      (& servers)
      (& suffixes)
      (byte_buf.str-as-bytes "192.0.2.7 local.test\n")
      1000)))

(define (hosts-answer? [state : (&mut native.Resolver)] [deadline : i64]) : bool
  (match (native.resolve!
    state
    "local.test."
    (resolver.Request (policy.OnlyV4) deadline 0)
    net.never-canceled)
    [(Resolved addresses)
      (and
        (= addresses.len 1)
        (ip.ip-eq?
          (policy.address-ref (& addresses) 0)
          (& (ip.V4 (ip.ipv4 192 0 2 7)))))]
    [_ false]))

(define (connect-numeric!
  [state : (&mut native.Resolver)]
  [listener : (&mut net.TcpListener)]
  [deadline : i64]) : i64
  (match (net.tcp-listener-local-address! listener)
    [(AddressError _) 4]
    [(Address endpoint)
      (match (native.resolve-and-connect!
        state
        "127.0.0.1"
        (cast (net.socket-addr-port endpoint) : u16)
        (connect.Request (policy.OnlyV4) deadline 1024 1)
        net.never-canceled)
        [(Connected stream _)
          (with ([client stream net.cleanup-tcp-stream]) 42)]
        [_ 5])]))

(define (main) : i64
  (let
    [deadline (+ (sockets.now-ms 0) 10000)]
    [limits (net.NetLimits (net.Deadline deadline) net.never-canceled 1024)]
    (match (native.open (snapshot))
      [(OpenFailed _) 1]
      [(Opened opened)
        (let
          [state opened]
          (unless (hosts-answer? (&mut state) deadline) (return 2))
          (match (net.tcp-listener-bind
            (sockets.adapter)
            (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
            limits)
            [(ListenerError _) 3]
            [(ListenerOk socket)
              (with
                ([listener socket net.cleanup-tcp-listener])
                (connect-numeric! (&mut state) (&mut listener) deadline))]))])))