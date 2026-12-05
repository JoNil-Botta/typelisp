(cfg compile-profile (import stdlib.iterator))
(cfg compile-profile (import compiler_allocation_profile as ledger))
(cfg compile-profile (import stdlib.arena))
(import net_resolver as dns)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.net)
(import stdlib.net.connect)
(import stdlib.net.ip)
(import stdlib.profile)
(import stdlib.net.resolver)
(import stdlib.net.resolver_socket as socket)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)

(defenum Scenario
  (Success)
  (RefuseFirst)
  (RefuseAll)
  (WaitAtEnd)
  (CancelBetween)
  (ExpireBetween)
  (BadFinish)
  (ExpireOnFinish)
  (CancelOnFinish)
  (WildcardPeer)
  (PeerError)
  (ExpireOnPeer)
  (CancelOnPeer)
  (CorruptInterrupt)
  (ClockDuringDns)
  (TransportUnsupported)
  (ClockDuringConnect))

(define last-endpoint : net.SocketAddr
  (net.empty-address))
(define scenario : Scenario
  (Success))
(define creates : i64
  0)
(define closes : i64
  0)
(define waits : i64
  0)
(define peer-calls : i64
  0)
(define first-work : i64
  0)
(define finish-calls : i64
  2)
(define fail-sample? : bool
  false)
(define dns-creates : i64
  0)
(define first-family : i64
  0)
(define second-family : i64
  0)
(define live : i64
  0)
(define tick : i64
  100)
(define canceled? : bool
  false)

(define (expect [ok? : bool] [message : (& str)]) : unit
  (unless ok? (io.panic message)))

(define (reset! [next : Scenario]) : unit
  (expect (= live 0) "stream leaked")
  (set! scenario next)
  (set! creates 0)
  (set! closes 0)
  (set! waits 0)
  (set! peer-calls 0)
  (set! first-work 0)
  (set! fail-sample? false)
  (set! dns-creates 0)
  (set! finish-calls 2)
  (set! first-family 0)
  (set! second-family 0)
  (set! tick 100)
  (set! canceled? false))

(define (now [_context : i64]) : i64
  (when fail-sample? (set! fail-sample? false) (set! tick 150) (return -1))
  tick)

(define (canceled) : bool
  canceled?)

(define (dispatch
  [ctx : i64]
  [req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (when
    (= req.kind (Datagram))
    (when
      (and
        (= req.operation (Create))
        (or (= scenario (ClockDuringDns)) (= scenario (TransportUnsupported))))
      (+= dns-creates 1)
      (let
        [error : net.NetError
          (if (= scenario (TransportUnsupported))
            (net.error (UnsupportedTarget))
            (begin
              (set! fail-sample? true)
              (match (net.stop-reason
                (net.NetAdapter ctx now dispatch)
                req.limits
                req.limits.work)
                [(Err e) e]
                [_ (io.panic "expected setup clock failure")])))]
        (return (net.NetReply (Failed error) buffer 1))))
    (when (= req.operation (Close)) (+= tick 10))
    (return (dns.dispatch ctx req buffer)))
  (let
    [step : net.NetStep
      (match req.operation
        [(Create)
          (expect (= live 0) "previous stream closed before next attempt")
          (expect (= (net.socket-addr-port req.address) 443) "destination port")
          (match req.limits.deadline
            [(Deadline d) (expect (= d 150) "absolute deadline restarted")]
            [_ (io.panic "connect missing deadline")])
          (when
            (and (= scenario (WaitAtEnd)) (= creates 0))
            (expect (= tick 130) "DNS retry and both families spent 30 ms"))
          (set! last-endpoint req.address)
          (+= creates 1)
          (when
            (= scenario (CorruptInterrupt))
            (return (net.NetReply (Interrupt) buffer -1)))
          (set! live creates)
          (when (= scenario (ClockDuringConnect)) (set! fail-sample? true))
          (if (= creates 1)
            (begin
              (set! first-work req.limits.work)
              (set! first-family (net.address-family req.address)))
            (begin
              (set! second-family (net.address-family req.address))
              (when
                (= scenario (BadFinish))
                (expect (= req.limits.work 1) "remaining work for next address"))))
          (if (or
            (match scenario
              [(or (Success) (WildcardPeer) (PeerError) (ExpireOnPeer)
                   (CancelOnPeer))
                true]
              [_ false])
            (and
              (or (= scenario (RefuseFirst)) (= scenario (BadFinish)))
              (= creates 2)))
            (Created live)
            (PendingConnect live))]
        [(FinishConnect)
          (expect (= live req.token) "finish losing token")
          (when
            (and (= scenario (ExpireOnFinish)) (= creates 2))
            (set! tick 150)
            (return (net.NetReply (Complete) buffer 2)))
          (when
            (= scenario (CancelOnFinish))
            (set! canceled? true)
            (return (net.NetReply (Complete) buffer 2)))
          (when
            (= scenario (BadFinish))
            (return (net.NetReply (Created live) buffer finish-calls)))
          (if (and (= scenario (WaitAtEnd)) (= creates 2))
            (Blocked)
            (begin
              (when (= scenario (WaitAtEnd)) (set! tick 145))
              (Failed
                (net.error
                  (if (= creates 1)
                    (ConnectionRefused)
                    (NetworkUnreachable))))))]
        [(PeerAddress)
          (expect (= live req.token) "peer lookup losing token")
          (expect (= req.limits.work 1) "peer lookup uses remaining work")
          (+= peer-calls 1)
          (when (= scenario (ExpireOnPeer)) (set! tick 150))
          (when (= scenario (CancelOnPeer)) (set! canceled? true))
          (if (= scenario (PeerError))
            (Failed (net.error (HostFailure)))
            (Endpoint
              (if (= (net.address-family last-endpoint) 4)
                (V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 443))
                (V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 443 0)))))]
        [(WaitWrite)
          (expect
            (and (= scenario (WaitAtEnd)) (= tick 145) (= req.value 5))
            "five milliseconds remain")
          (+= waits 1)
          (+= tick req.value)
          (Blocked)]
        [(Close)
          (expect
            (and (> live 0) (= live req.token))
            "close same token exactly once")
          (set! live 0)
          (+= closes 1)
          (when (= scenario (ExpireBetween)) (set! tick 150))
          (when (= scenario (CancelBetween)) (set! canceled? true))
          (Complete)]
        [_ (io.panic "unexpected destination operation")])]
    (net.NetReply
      step
      buffer
      (if (= req.operation (FinishConnect))
        2
        1))))

(define (run
  [state : (&mut resolver.Resolver)]
  [host : (& str)]
  [family : policy.FamilyPolicy]
  [work : i64]
  [cap : i64]) : connect.Result
  (connect.resolve-and-connect!
    state
    host
    443
    (connect.Request family 150 work cap)
    (query.Capabilities (net.NetAdapter 0 now dispatch) dns.entropy canceled)))

(define (winner [result : connect.Result] [family : i64]) : unit
  (match result
    [(Connected stream remote)
      (expect
        (query.endpoint-equal? remote last-endpoint)
        "returned concrete endpoint")
      (expect (= (net.address-family remote) family) "connected family")
      (expect (= (net.socket-addr-port remote) 443) "connected endpoint")
      (expect (> live 0) "returned live stream")
      (expect
        (net.status-ok? (net.tcp-stream-close! (&mut stream)))
        "winner closes once")
      (net.cleanup-tcp-stream stream)]
    [_ (io.panic "expected connected stream")]))

(define (no-error? [category : connect.Category]) : bool
  (match category
    [(None) true]
    [_ false]))

(define (check-successful-stop [log : connect.Attempts]) : unit
  (expect
    (and
      (= log.count 1)
      (no-error? log.last)
      (no-error? log.first-v4)
      (no-error? log.first-v6))
    "successful socket attempt counts without a socket error"))

(define (check-peer-error [log : connect.Attempts] [kind : net.NetErrorKind]) : unit
  (match log.last
    [(Failed actual)
      (expect (and (= log.count 1) (= actual kind)) "peer failure diagnostics")]
    [_ (io.panic "peer failure has no category")]))

(define (late-success) : unit
  (let
    [state (dns.open "192.0.2.9 mix.test\n2001:db8::8 mix.test\n" "" 0)]
    (reset! (ExpireOnFinish))
    (match (run (&mut state) "mix.test" (V4ThenV6) 6 2)
      [(Stopped (TimedOut) log)
        (expect
          (and (= log.count 2) (= creates 2) (= closes 2) (= live 0))
          "late successful finish closes and counts both attempts")
        (match log.last
          [(Failed (ConnectionRefused)) unit]
          [_ (io.panic "late finish preserves last error")])
        (match log.first-v4
          [(Failed (ConnectionRefused)) unit]
          [_ (io.panic "late finish preserves first error")])
        (expect
          (no-error? log.first-v6)
          "successful IPv6 attempt has no socket error")]
      [_ (io.panic "late finish published a stream")])
    (reset! (CancelOnFinish))
    (match (run (&mut state) "mix.test" (V4ThenV6) 3 2)
      [(Stopped (Canceled) log)
        (check-successful-stop log)
        (expect
          (and (= creates 1) (= closes 1) (= live 0))
          "canceled successful finish closes once with no work left")]
      [_ (io.panic "canceled finish published a stream")])))

(define (wildcard-winner [result : connect.Result] [expected : net.SocketAddr]) : unit
  (match result
    [(Connected stream peer)
      (expect
        (and (= peer-calls 1) (query.endpoint-equal? peer expected))
        "wildcard resolved to the adapter's concrete peer")
      (net.cleanup-tcp-stream stream)]
    [_ (io.panic "wildcard connect failed")])
  (expect (and (= closes 1) (= live 0)) "wildcard winner closes once"))

(define (wildcard-peers) : unit
  (let
    [state (dns.open "" "nameserver 192.0.2.1\n" 0)]
    [v4 : net.SocketAddr (V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 443))]
    [v6 : net.SocketAddr
      (V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 443 0))]
    (reset! (WildcardPeer))
    (wildcard-winner (run (&mut state) "0.0.0.0" (OnlyV4) 2 1) v4)
    (reset! (WildcardPeer))
    (wildcard-winner (run (&mut state) "::" (OnlyV6) 2 1) v6)
    (reset! (WildcardPeer))
    (dns.turn "wildcard.test." 1 (UnspecifiedV4))
    (wildcard-winner (run (&mut state) "wildcard.test." (OnlyV4) 3 1) v4)
    (dns.finish)
    (reset! (WildcardPeer))
    (match (run (&mut state) "0.0.0.0" (OnlyV4) 1 1)
      [(Stopped (WorkExhausted) log)
        (check-peer-error log (WorkExhausted))
        (expect (= peer-calls 0) "no work to dispatch a peer query")]
      [_ (io.panic "wildcard lookup bypassed work allowance")])
    (expect (and (= closes 1) (= live 0)) "peer work exhaustion rolls back")
    (reset! (PeerError))
    (match (run (&mut state) "0.0.0.0" (OnlyV4) 2 1)
      [(Stopped (ConnectFailed) log) (check-peer-error log (HostFailure))]
      [_ (io.panic "peer query failure was lost")])
    (expect
      (and (= peer-calls 1) (= closes 1) (= live 0))
      "peer failure rolls back")
    (reset! (ExpireOnPeer))
    (match (run (&mut state) "0.0.0.0" (OnlyV4) 2 1)
      [(Stopped (TimedOut) log) (check-successful-stop log)]
      [_ (io.panic "late peer query published a stream")])
    (expect
      (and (= peer-calls 1) (= closes 1) (= live 0))
      "late peer rolls back")
    (reset! (CancelOnPeer))
    (match (run (&mut state) "::" (OnlyV6) 2 1)
      [(Stopped (Canceled) log) (check-successful-stop log)]
      [_ (io.panic "canceled peer query published a stream")])
    (expect
      (and (= peer-calls 1) (= closes 1) (= live 0))
      "canceled peer rolls back")))

(define (stopped-before-hosts) : unit
  (let
    [empty (dns.open "" "" 0)]
    [populated
      (dns.open
        "192.0.2.1 many.test\n192.0.2.2 many.test\n192.0.2.3 many.test\n192.0.2.4 many.test\n192.0.2.5 many.test\n192.0.2.6 many.test\n192.0.2.7 many.test\n192.0.2.8 many.test\n"
        ""
        0)]
    (reset! (Success))
    (set! canceled? true)
    (let
      [before : i64 (profile.alloc-total)]
      (match (run (&mut empty) "many.test" (OnlyV4) 1 1)
        [(Stopped (Canceled) _) unit]
        [_ (io.panic "empty hosts cancellation")])
      (let
        [parse-bytes : i64 (- (profile.alloc-total) before)]
        [before-canceled : i64 (profile.alloc-total)]
        (match (run (&mut populated) "many.test" (OnlyV4) 1 1)
          [(Stopped (Canceled) log)
            (expect (= log.count 0) "no attempted sockets")]
          [_ (io.panic "hosts cancellation")])
        (expect
          (= (- (profile.alloc-total) before-canceled) parse-bytes)
          "cancellation did not allocate hosts lookup results")
        (set! canceled? false)
        (set! tick 150)
        (let
          [before-expired : i64 (profile.alloc-total)]
          (match (run (&mut populated) "many.test" (OnlyV4) 1 1)
            [(Stopped (TimedOut) log)
              (expect (= log.count 0) "no attempted sockets")]
            [_ (io.panic "hosts deadline")])
          (expect
            (= (- (profile.alloc-total) before-expired) parse-bytes)
            "deadline did not allocate hosts lookup results"))))
    (expect (= creates 0) "stopped hosts lookup reached no destination")))

(define (selection) : unit
  (let
    [state : resolver.Resolver
      (dns.open "192.0.2.9 mix.test\n2001:db8::8 mix.test\n" "" 0)]
    (reset! (Success))
    (winner (run (&mut state) "192.0.2.1" (OnlyV4) 1 1) 4)
    (reset! (Success))
    (winner (run (&mut state) "::1" (OnlyV6) 1 1) 6)
    (reset! (Success))
    (match (run (&mut state) "::1" (OnlyV4) 1 1)
      [(Stopped (Dns (NoData)) log)
        (expect (= log.count 0) "literal family filter")]
      [_ (io.panic "excluded literal")])
    (winner (run (&mut state) "mix.test" (OnlyV4) 1 1) 4)
    (reset! (Success))
    (winner (run (&mut state) "mix.test" (OnlyV6) 1 1) 6)
    (reset! (Success))
    (with
      ([outcome
          (run (&mut state) "mix.test" (OnlyV4) 1 1)
          connect.cleanup-connect-result])
      (expect (= live 1) "result owns winner until scope exit"))
    (expect
      (and (= live 0) (= closes 1))
      "discarded successful result closes once")
    (reset! (RefuseFirst))
    (winner (run (&mut state) "mix.test" (V6ThenV4) 4 2) 4)
    (expect
      (and (= first-family 6) (= second-family 4) (= closes 2))
      "refusal then success")
    (reset! (RefuseAll))
    (match (run (&mut state) "mix.test" (V4ThenV6) 6 2)
      [(Stopped (ConnectFailed) log)
        (expect
          (and
            (= first-family 4)
            (= second-family 6)
            (= closes 2)
            (= log.count 2))
          "all failed")
        (match log.first-v4
          [(Failed (ConnectionRefused)) unit]
          [_ (io.panic "v4 category")])
        (match log.first-v6
          [(Failed (NetworkUnreachable)) unit]
          [_ (io.panic "v6 category")])
        (match log.last
          [(Failed (NetworkUnreachable)) unit]
          [_ (io.panic "last category")])]
      [_ (io.panic "expected connect failure")])
    (reset! (RefuseAll))
    (match (run (&mut state) "mix.test" (V4ThenV6) 6 1)
      [(Stopped (AddressCap) log)
        (expect (and (= log.count 1) (= creates 1) (= closes 1)) "attempt cap")]
      [_ (io.panic "expected address cap")])
    (reset! (CancelBetween))
    (match (run (&mut state) "mix.test" (V4ThenV6) 6 2)
      [(Stopped (Canceled) log)
        (expect
          (and (= log.count 1) (= creates 1) (= closes 1))
          "cancel between endpoints")]
      [_ (io.panic "expected cancellation")])
    (reset! (CancelBetween))
    (match (run (&mut state) "mix.test" (V4ThenV6) 1 2)
      [(Stopped (Canceled) log)
        (expect
          (and (= log.count 1) (= creates 1) (= closes 1))
          "canceled while closing exhausted attempt")]
      [_ (io.panic "rollback cancellation before work exhaustion")])
    (reset! (ExpireBetween))
    (match (run (&mut state) "mix.test" (V4ThenV6) 1 2)
      [(Stopped (TimedOut) log)
        (expect
          (and (= log.count 1) (= creates 1) (= closes 1))
          "expired while closing exhausted attempt")]
      [_ (io.panic "rollback deadline before work exhaustion")])
    (dns.finish)))

(define (corrupt-finish) : unit
  (let
    [state (dns.open "192.0.2.9 mix.test\n2001:db8::8 mix.test\n" "" 0)]
    (reset! (CorruptInterrupt))
    (match (run (&mut state) "mix.test" (V4ThenV6) 3 2)
      [(Stopped (WorkExhausted) log)
        (expect
          (and (= creates 1) (= closes 0) (= log.count 1))
          "invalid create count consumes allowance")
        (match log.last
          [(Failed (AdapterCorrupt)) unit]
          [_ (io.panic "invalid interrupt count category")])]
      [_ (io.panic "expected exhausted create allowance")])
    (reset! (BadFinish))
    (winner (run (&mut state) "mix.test" (V4ThenV6) 4 2) 6)
    (reset! (BadFinish))
    (set! finish-calls 0)
    (winner (run (&mut state) "mix.test" (V4ThenV6) 3 2) 6)
    (for [calls (array 2 3 -1)]
      (reset! (BadFinish))
      (set! finish-calls (cast calls : i64))
      (match (run (&mut state) "mix.test" (V4ThenV6) 3 2)
        [(Stopped (WorkExhausted) log)
          (expect
            (and (= creates 1) (= closes 1) (= log.count 1))
            "corrupt finish cannot overspend")
          (match log.last
            [(Failed (AdapterCorrupt)) unit]
            [_ (io.panic "corrupt finish category")])]
        [_ (io.panic "expected exhausted corrupt finish")]))))

(define (factory-errors) : unit
  (let
    [state
      (dns.open
        "192.0.2.9 mix.test\n2001:db8::8 mix.test\n"
        "nameserver 192.0.2.1\n"
        0)]
    [adapter (net.NetAdapter 0 now dispatch)]
    (reset! (ClockDuringDns))
    (match (socket.resolve!
      (&mut state)
      (& adapter)
      "remote.test."
      (resolver.Request (OnlyV4) 150 8)
      canceled)
      [(ResolveFailed (ClockUnavailable)) unit]
      [_ (io.panic "DNS setup lost clock failure")])
    (expect
      (and (= dns-creates 1) (= (now 0) 150))
      "transient DNS setup clock failure")
    (reset! (ClockDuringDns))
    (match (run (&mut state) "remote.test." (OnlyV4) 8 2)
      [(Stopped (ClockUnavailable) log)
        (expect
          (and (= log.count 0) (= dns-creates 1) (= creates 0))
          "DNS clock stopped before destination")]
      [_ (io.panic "connect lost DNS clock failure")])
    (reset! (TransportUnsupported))
    (match (socket.resolve!
      (&mut state)
      (& adapter)
      "remote.test."
      (resolver.Request (OnlyV4) 150 8)
      canceled)
      [(ResolveFailed (TransportUnavailable (SocketError error)))
        (expect
          (= error.kind (UnsupportedTarget))
          "genuine unsupported transport")]
      [_ (io.panic "transport incorrectly reported as clock failure")])
    (reset! (ClockDuringConnect))
    (match (run (&mut state) "mix.test" (V4ThenV6) 8 2)
      [(Stopped (ClockUnavailable) log)
        (expect
          (and (= log.count 1) (= creates 1) (= closes 1) (= (now 0) 150))
          "charged transient clock failure stops list")]
      [_ (io.panic "connect lost destination clock failure")])))

(define (stops) : unit
  (let
    [state : resolver.Resolver (dns.open "" "nameserver 192.0.2.1\n" 0)]
    (reset! (Success))
    (cfg
      compile-profile
      (let
        [host : String "example.invalid"]
        [owner : i64 (arena.raw-handle (arena.current))]
        [before : i64
          (ledger.compiler-allocation-profile-arena-bump-bytes owner)]
        (for [pass (iterator.range 0 64)]
          (match (run (&mut state) (& host) (OnlyV4) 5 1)
            [(Stopped (Dns (NotFound)) _) unit]
            [_ (io.panic "reserved name reached the network")]))
        (expect
          (= (ledger.compiler-allocation-profile-arena-bump-bytes owner) before)
          "local misses release parser storage")))
    (match (run (&mut state) "invalid host" (OnlyV4) 5 1)
      [(Stopped (Dns (InvalidName _)) _) unit]
      [_ (io.panic "invalid DNS input")])
    (match (run (&mut state) "valid.test." (OnlyV4) -1 1)
      [(Stopped (InvalidRequest) _) unit]
      [_ (io.panic "invalid budget")])
    (match (run (&mut state) "valid.test." (OnlyV4) 5 0)
      [(Stopped (AddressCap) _) unit]
      [_ (io.panic "empty prefix")])
    (set! canceled? true)
    (set! tick 150)
    (match (run (&mut state) "valid.test." (OnlyV4) 0 1)
      [(Stopped (Canceled) _) unit]
      [_ (io.panic "cancellation before DNS")])
    (set! canceled? false)
    (match (run (&mut state) "valid.test." (OnlyV4) 0 1)
      [(Stopped (TimedOut) _) unit]
      [_ (io.panic "deadline before DNS")])
    (set! tick -1)
    (match (run (&mut state) "valid.test." (OnlyV4) 5 1)
      [(Stopped (ClockUnavailable) _) unit]
      [_ (io.panic "clock failure")])
    (set! tick 100)
    (match (run (&mut state) "valid.test." (OnlyV4) 0 1)
      [(Stopped (WorkExhausted) _) unit]
      [_ (io.panic "DNS exchange allowance")])
    (expect (= creates 0) "no destination calls")
    (dns.finish)
    (dns.turn "missing.test." 1 (NameAbsent))
    (match (run (&mut state) "missing.test." (OnlyV4) 8 2)
      [(Stopped (Dns (NotFound)) _) unit]
      [_ (io.panic "NXDOMAIN preserved")])
    (dns.finish)
    (dns.turn "empty.test." 28 (TypeAbsent))
    (match (run (&mut state) "empty.test." (OnlyV6) 8 2)
      [(Stopped (Dns (NoData)) _) unit]
      [_ (io.panic "NODATA preserved")])
    (dns.finish)
    (dns.turn "cached.test." 1 (Addresses))
    (winner (run (&mut state) "cached.test." (OnlyV4) 2 1) 4)
    (expect (= first-work 1) "fresh exchange charged")
    (dns.finish)
    (winner (run (&mut state) "cached.test." (OnlyV4) 1 1) 4)
    (expect (= closes 2) "cached answer connects without DNS work")
    (dns.finish)))

(define (dns-timing) : unit
  (let
    [state : resolver.Resolver (dns.open "" "nameserver 192.0.2.1\n" 0)]
    (reset! (Success))
    (dns.turn "retry.test." 1 (Late))
    (dns.turn "retry.test." 1 (Late))
    (match (run (&mut state) "retry.test." (OnlyV4) 4 2)
      [(Stopped (Dns (Timeout)) log)
        (expect (= log.count 0) "per-server timeouts stay in DNS")]
      [_ (io.panic "DNS timeout before overall deadline")])
    (dns.finish)
    (set! tick 140)
    (dns.turn "expires.test." 1 (Addresses))
    (match (run (&mut state) "expires.test." (OnlyV4) 4 2)
      [(Stopped (TimedOut) log) (expect (= log.count 0) "deadline during DNS")]
      [_ (io.panic "overall deadline before DNS commit")])
    (expect (= creates 0) "expired DNS result cannot open a stream")
    (dns.finish)))

(define (main) : i64
  (late-success)
  (wildcard-peers)
  (stopped-before-hosts)
  (selection)
  (corrupt-finish)
  (factory-errors)
  (stops)
  (dns-timing)
  (let
    [state : resolver.Resolver (dns.open "" "nameserver 192.0.2.1\n" 0)]
    (reset! (WaitAtEnd))
    (dns.turn "one.test." 1 (ServerError))
    (dns.turn "one.test." 1 (TwoV4Addresses))
    (dns.turn "one.test." 28 (Addresses))
    (match (run (&mut state) "one.test." (V4ThenV6) 20 3)
      [(Stopped (TimedOut) log) (expect (= log.count 2) "timed out mid-list")]
      [_ (io.panic "expected shared deadline")])
    (expect
      (and
        (= first-work 17)
        (= creates 2)
        (= waits 1)
        (= closes 2)
        (= tick 150))
      "three DNS exchanges and two closes")
    (dns.finish))
  (let
    [state : resolver.Resolver (dns.open "" "nameserver 192.0.2.1\n" 0)]
    (reset! (RefuseAll))
    (dns.turn "two.test." 1 (Addresses))
    (dns.turn "two.test." 28 (Addresses))
    (match (run (&mut state) "two.test." (V4ThenV6) 5 2)
      [(Stopped (WorkExhausted) log)
        (expect (= log.count 1) "no second create")]
      [_ (io.panic "expected shared work exhaustion")])
    (expect
      (and (= first-work 3) (= creates 1) (= closes 1))
      "DNS and failed connect consume five")
    (dns.finish))
  42)