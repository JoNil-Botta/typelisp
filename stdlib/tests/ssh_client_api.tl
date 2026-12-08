;# ssh_client over real loopback TCP against in-process peers that never speak
;# SSH: dialing through the resolver, the client identification on the wire,
;# a silent peer bounded by the deadline, cancellation, a closing peer, a
;# non-SSH peer and a port outside 1..65535. No external process runs.
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.net)
(import stdlib.net.connect)
(import stdlib.net.ip)
(import stdlib.net.resolver_policy as family)
(import stdlib.net.resolver_config as config)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_key_login as key_login)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  ssh_client_api.key_login) as keys)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.test)
(cfg linux (import stdlib.net.resolver_linux as native))
(cfg windows (import stdlib.net.resolver_windows as native))
(cfg linux (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))

(include-str clear-key "stdlib/tests/fixtures/openssh-private-key/clear.txt")

;: Pinned row for an unrelated key: no case may reach a trust decision.
(define (pin) : String
  "127.0.0.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILtyRJKCHiFT+JGfG4Ks3U/mF+IMzUg+UzRkUwbD+r09\n")

;: The probe of the cancellation case.
(define (always) : bool
  true)

;: The probe of every other case.
(define (never) : bool
  false)

;: A configuration whose deadline is `ms` from now.
(define (within [ms : i64] [canceled : (-> bool)]) : ssh.Config
  (ssh.config (+ (ssh.now) ms) canceled))

;: The loopback endpoint at `port`.
(define (endpoint [port : i64]) : ssh.Endpoint
  (ssh.Endpoint "alice" "127.0.0.1" (parse.KnownHostsHostName) port))

;: Bind a listener on an ephemeral loopback port.
(define (listen) : net.TcpListener
  (match (net.socket-addr-v4 (ip.ipv4 127 0 0 1) 0)
    [(Address loopback)
      (match (net.tcp-listener-bind
        (sockets.adapter)
        loopback
        (net.default-limits))
        [(ListenerOk listener) listener]
        [(ListenerError _) (io.panic "loopback bind")])]
    [(AddressError _) (io.panic "loopback address")]))

;: The bound port of a listener.
(define (port-of [listener : (&mut net.TcpListener)]) : i64
  (match (net.tcp-listener-local-address! listener)
    [(Address local) (net.socket-addr-port local)]
    [(AddressError _) (io.panic "loopback port")]))

;: A resolver with an explicit empty configuration; IP literals bypass DNS.
(define (open-resolver) : native.Resolver
  (let
    [servers : (Array config.Nameserver 0) (make-array config.Nameserver 0)]
    [suffixes : (Array String 0) (make-array String 0)]
    [hosts (buf.str-as-bytes "")]
    (match (native.open
      (config.from-explicit (& servers) (& suffixes) hosts 1000))
      [(Opened state) state]
      [(OpenFailed _) (io.panic "resolver open")])))

;: Resolve and connect the endpoint, then box the stream for ssh_client.
(define (dial [port : i64] [conf : (& ssh.Config)]) : ssh.Socket
  (let
    [state (open-resolver)]
    [target (endpoint port)]
    (match (ssh.connect-port (& target))
      [(NoPort) (io.panic "loopback port out of range")]
      [(TcpPort tcp)
        (match (native.resolve-and-connect!
          (&mut state)
          (& target.host)
          tcp
          (connect.Request (family.V6ThenV4) conf.deadline conf.work 16)
          conf.canceled)
          [(Connected stream _) (ssh.socket stream conf)]
          [(Stopped _ _) (io.panic "loopback dial failed")])])))

;: Accept the dialed connection on the server side.
(define (accept [listener : (&mut net.TcpListener)]) : net.TcpStream
  (match (net.tcp-listener-accept!
    listener
    (net.NetLimits (net.Deadline (+ (ssh.now) 5000)) net.never-canceled 1024))
    [(AcceptOk stream _) stream]
    [(AcceptError _) (io.panic "loopback accept")]))

;: Write `text` from the server side.
(define (serve! [stream : (&mut net.TcpStream)] [text : String]) : unit
  (let
    [view (buf.str-as-bytes (& text))]
    [sent
      (net.tcp-stream-write-all!
        stream
        view
        0
        (buf.bytes-length view)
        (net.NetLimits
          (net.Deadline (+ (ssh.now) 5000))
          net.never-canceled
          1024))]
    (test.assert-i64-eq sent.count (buf.bytes-length view) "server bytes sent")))

;: Log in over a socket with the fixture key; the result's failure.
(define (login-failure [s : ssh.Socket] [port : i64] [conf : (& ssh.Config)]) : ssh.Failure
  (let
    [attempts (private_key.attempts 0)]
    [row (pin)]
    [sources (array (buf.from-bytes (buf.str-as-bytes (& row))))]
    (match (private_key.unlock-within
      (buf.str-as-bytes (& clear-key))
      private_key.no-passphrase
      (&mut attempts)
      conf.deadline
      conf.work)
      [(Rejected _) (io.panic "clear key fixture rejected")]
      [(UnlockedRsa other)
        (private_key.close-rsa-key other)
        (io.panic "clear key fixture is Ed25519")]
      [(Unlocked key)
        (with
          ([owned key private_key.close-key])
          (match (keys.login
            s
            (& (endpoint port))
            (& sources)
            (private_key.context (&mut owned))
            conf)
            [(Connected session)
              (ssh.close-session session)
              (io.panic "a non-SSH peer authenticated")]
            [(NotConnected why) why]))])))

;: A stable code for the failures these cases expect.
(define (failure-code [f : (& ssh.Failure)]) : i64
  (match f
    [(TimedOut) 1]
    [(Cancelled) 2]
    [(TransportFailed _) 3]
    [_ 0]))

;: The silent peer: the client's identification arrives, then the deadline
;: stops the handshake without waiting past it.
(define (check-silent) : unit
  (with
    ([listener (listen) net.cleanup-tcp-listener])
    (let
      [port (port-of (&mut listener))]
      [conf (within 400 never)]
      [s (dial port (& conf))]
      (with
        ([peer (accept (&mut listener)) net.cleanup-tcp-stream])
        (let
          [started (ssh.now)]
          [why (login-failure s port (& conf))]
          [elapsed (- (ssh.now) started)]
          [ident (buf.from-array (__tl_make-array u8 20))]
          (test.assert-i64-eq (failure-code (& why)) 1 "silent peer timed out")
          (test.assert-true (< elapsed 5000) "deadline bounds the wait")
          (let
            [got
              (net.tcp-stream-read-exact!
                (&mut peer)
                (buf.as-mut-bytes (&mut ident))
                0
                20
                (net.NetLimits
                  (net.Deadline (+ (ssh.now) 5000))
                  net.never-canceled
                  1024))]
            (test.assert-i64-eq got.count 20 "identification length")
            (test.assert-true
              (ua.same-bytes?
                (buf.as-bytes (& ident))
                (buf.str-as-bytes "SSH-2.0-TypeLisp_1\r\n"))
              "client identification on the wire")))))))

;: A cancelled call stops before the peer speaks.
(define (check-cancelled) : unit
  (with
    ([listener (listen) net.cleanup-tcp-listener])
    (let
      [port (port-of (&mut listener))]
      [dial-conf (within 5000 never)]
      [s (dial port (& dial-conf))]
      [conf (within 5000 always)]
      (with
        ([peer (accept (&mut listener)) net.cleanup-tcp-stream])
        (ssh.set-deadline! (&mut s) conf.deadline)
        (let
          [why (login-failure s port (& conf))]
          (test.assert-i64-eq (failure-code (& why)) 2 "cancelled"))))))

;: A peer that sends `text` and closes fails the transport.
(define (check-peer [text : String] [message : String]) : unit
  (with
    ([listener (listen) net.cleanup-tcp-listener])
    (let
      [port (port-of (&mut listener))]
      [conf (within 5000 never)]
      [s (dial port (& conf))]
      (with
        ([peer (accept (&mut listener)) net.cleanup-tcp-stream])
        (serve! (&mut peer) text)
        (match (net.tcp-stream-close! (&mut peer))
          [_ unit])
        (let
          [why (login-failure s port (& conf))]
          (test.assert-i64-eq (failure-code (& why)) 3 message))))))

;: An endpoint port outside 1..65535 is never dialed.
(define (check-port) : unit
  (test.assert-true
    (match (ssh.connect-port (& (endpoint 0)))
      [(NoPort) true]
      [(TcpPort _) false])
    "port zero is invalid")
  (test.assert-true
    (match (ssh.connect-port (& (endpoint 65536)))
      [(NoPort) true]
      [(TcpPort _) false])
    "port 65536 is invalid"))

;: Run every loopback case; 42 on success.
(define (main) : i64
  (check-silent)
  (check-cancelled)
  (check-peer "" "closing peer")
  (check-peer "HTTP/1.1 400 Bad Request\r\n\r\n" "non-SSH peer")
  (check-port)
  42)