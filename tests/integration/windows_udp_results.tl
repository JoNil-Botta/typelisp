(import stdlib.net)
(import stdlib.net.ip)
(cfg windows (import stdlib.net_windows_winsock as ws))
(import stdlib.net_windows_socket as core)
(import stdlib.net_windows as udp)
(import stdlib.test)

(define (check-endpoint [endpoint : net.SocketAddr]) : unit
  (let
    [name : core.Name (core.encode endpoint)]
    [family : i64 (net.address-family endpoint)]
    [length : i32 (core.name-size family)]
    (match (core.decode name length family)
      [(Address got)
        (test.assert-true
          (ip.ip-eq?
            (& (net.socket-addr-ip got))
            (& (net.socket-addr-ip endpoint)))
          "network bytes")
        (test.assert-i64-eq (net.socket-addr-port got) 43981 "port")
        (test.assert-i64-eq
          (net.socket-addr-scope-id got)
          (net.socket-addr-scope-id endpoint)
          "scope")]
      [_ (test.assert-true false "endpoint")])
    (test.assert-i64-eq
      (cast (array-ref name.port 0) : i64)
      171
      "high port byte")
    (test.assert-i64-eq
      (cast (array-ref name.port 1) : i64)
      205
      "low port byte")
    (match (udp.received -1 10040 65507 true name length family)
      [(DatagramFrom 65507 true _) unit]
      [_ (test.assert-true false "maximum truncated prefix")])
    (match (udp.received -1 10040 0 true name length family)
      [(DatagramFrom 0 true _) unit]
      [_ (test.assert-true false "zero truncated prefix")])
    (match (udp.received 0 0 0 true name length family)
      [(DatagramFrom 0 false _) unit]
      [_ (test.assert-true false "empty packet")])
    (match (udp.received -1 10040 4 true name (+ length 1) family)
      [(MetadataFailure 4 true) unit]
      [_ (test.assert-true false "oversize name after truncation")])
    (match (udp.received 1 0 1 true name (- length 1) family)
      [(MetadataFailure 1 false) unit]
      [_ (test.assert-true false "short name after commit")])
    (match (udp.received 2 0 1 false name length family)
      [(MetadataFailure 0 false) unit]
      [_ (test.assert-true false "impossible connected receive count")])
    (match (udp.received 1 10040 0 true name length family)
      [(MetadataFailure 0 false) unit]
      [_ (test.assert-true false "impossible receive-from count")])
    (match (udp.received -2 10040 4 true name length family)
      [(Failed e)
        (test.assert-true
          (= e.kind (net.AdapterCorrupt))
          "negative receive count")]
      [_ (test.assert-true false "negative receive count accepted")])
    (match (udp.received -1 10054 4 true name length family)
      [(Failed e) (test.assert-i64-eq e.code 10054 "asynchronous UDP reset")]
      [_ (test.assert-true false "reset has no committed count")])
    (when
      (= family 6)
      (set! (array-ref name.body 0) 1)
      (match (udp.received 3 0 4 true name length family)
        [(MetadataFailure 3 false) unit]
        [_ (test.assert-true false "unsupported flow info")]))
    (set! name.family 0)
    (match (core.decode name length family)
      [(AddressError _) unit]
      [_ (test.assert-true false "wrong family")])))

(define (main) : i64
  (cfg
    windows
    (test.assert-true (ws.winsock-abi-layout-ok?) "Winsock ABI")
    unit)
  (test.assert-i64-eq (comptime (size-of (type core.Name))) 28 "full sockaddr")
  (test.assert-i64-eq
    (comptime (align-of (type core.Name)))
    4
    "sockaddr alignment")
  (test.assert-i64-eq
    (comptime (offset-of (type core.Name) scope))
    24
    "sin6_scope_id")
  (check-endpoint (net.V4 (net.SocketAddrV4 (ip.ipv4 192 0 2 254) 43981)))
  (check-endpoint
    (net.V6 (net.SocketAddrV6 (ip.ipv6 1 2 3 4 5 6 7 8) 43981 4294967295)))
  (match (udp.sent 0 0 0)
    [(Data 0 false) unit]
    [_ (test.assert-true false "empty send")])
  (match (udp.sent 4 0 5)
    [(Data 4 false) unit]
    [_ (test.assert-true false "short send count")])
  (match (core.wsa-error 10091).kind
    [(Unavailable) unit]
    [_ (test.assert-true false "WSASYSNOTREADY")])
  (match (core.wsa-error 10092).kind
    [(Unavailable) unit]
    [_ (test.assert-true false "WSAVERNOTSUPPORTED")])
  (match (core.wsa-error 10067).kind
    [(ResourceExhausted) unit]
    [_ (test.assert-true false "WSAEPROCLIM")])
  (match (udp.sent 65507 0 65507)
    [(Data 65507 false) unit]
    [_ (test.assert-true false "maximum send")])
  (match (udp.sent -1 10040 1)
    [(Failed e)
      (match e.kind
        [(MessageTooLarge) unit]
        [_ (test.assert-true false "send error kind")])]
    [_ (test.assert-true false "oversized send")])
  (match (udp.sent -1 10035 1)
    [(Failed e)
      (test.assert-i64-eq e.code 10035 "original WSA code")
      (match e.kind
        [(WouldBlock) unit]
        [_ (test.assert-true false "retry kind")])
      (match (net.transfer-retry-step (net.Failed e))
        [(Blocked) unit]
        [_ (test.assert-true false "wait control")])]
    [_ (test.assert-true false "would block")])
  (match (udp.sent -1 10004 1)
    [(Failed e)
      (test.assert-i64-eq e.code 10004 "original WSA code")
      (match e.kind
        [(Interrupted) unit]
        [_ (test.assert-true false "retry kind")])
      (match (net.transfer-retry-step (net.Failed e))
        [(Interrupt) unit]
        [_ (test.assert-true false "wait control")])]
    [_ (test.assert-true false "interrupted")])
  (match (core.option-value (net.Broadcast) -1 4)
    [(OptionValue 1) unit]
    [_ (test.assert-true false "BOOL true")])
  (match (core.option-value (net.UnicastHopLimit) 256 4)
    [(Failed _) unit]
    [_ (test.assert-true false "invalid hop count")])
  (match (core.option-value (net.TakeError) 10061 3)
    [(Failed _) unit]
    [_ (test.assert-true false "consumed malformed SO_ERROR")])
  (match (core.option-value (net.TakeError) 10061 4)
    [(PendingError e)
      (test.assert-i64-eq e.code 10061 "pending error provenance")]
    [_ (test.assert-true false "SO_ERROR")])
  (let
    [socket : u64 4294967297]
    (match (core.ready-result 1 1 socket 0 0 socket)
      [(Complete) unit]
      [_ (test.assert-true false "ready")])
    (match (core.ready-result 0 0 0 0 0 socket)
      [(Blocked) unit]
      [_ (test.assert-true false "timeout")])
    (match (core.ready-result 1 1 1 0 0 socket)
      [(Failed _) unit]
      [_ (test.assert-true false "high SOCKET bits")])
    (match (core.ready-result 1 2 socket 0 0 socket)
      [(Failed _) unit]
      [_ (test.assert-true false "set count")])
    (match (core.ready-result 0 1 socket 0 0 socket)
      [(Failed _) unit]
      [_ (test.assert-true false "sum of sets")]))
  42)