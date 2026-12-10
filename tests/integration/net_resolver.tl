(import stdlib.thread)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.dns.wire)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_cache as cache)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)
(import stdlib.string)
(import stdlib.profile)

(defenum Reply
  (Addresses)
  (UnspecifiedV4)
  (TwoV4Addresses)
  (NameAbsent)
  (TypeAbsent)
  (AliasFirst)
  (AliasSecond)
  (AliasVia)
  (AliasSearch)
  (AliasDenied)
  (ServerError)
  (Refusal)
  (BadPacket)
  (Failure)
  (Late)
  (LostCapability)
  (WorkLimit))

(defstruct Turn
  (name wire.DnsName)
  (qtype u16)
  (reply Reply))

(define turns : (Array Turn 20)
  (make-array Turn 20))
(define size : i64
  0)
(define sent : i64
  0)
(define opened : i64
  0)
(define closed : i64
  0)
(define active : i64
  0)
(define peer : net.SocketAddr
  (net.empty-address))
(define tick : i64
  10)
(define expiry : i64
  10000)
(define after-close : i64
  0)
(define close-tick : i64
  0)
(define canceled? : bool
  false)
(define cancel-before-commit? : bool
  false)
(define post-close-checks : i64
  0)
(define entropy-ok? : bool
  true)

(define (expect [ok? : bool] [message : (& str)]) : unit
  (unless ok? (io.panic message)))

(define local-probes : i64
  0)
(define stop-local? : bool
  false)
(define clock-step : i64
  0)
(define rr-ttl : i64
  1)
(define first-close-tick : i64
  0)

(define (now [_context : i64]) : i64
  (let
    [sample : i64 tick]
    (+= tick clock-step)
    sample))

(define (canceled) : bool
  (when stop-local? (+= local-probes 1))
  (when
    (and cancel-before-commit? (= closed size) (> closed 0))
    (+= post-close-checks 1))
  (or canceled? (= local-probes 2) (= post-close-checks 2)))

(define (entropy) : query.QueryId
  (if entropy-ok?
    (FreshId (cast (+ opened 1024) : u16))
    (EntropyUnavailable)))

(define (turn [name : (& str)] [qtype : u16] [reply : Reply]) : unit
  (match (wire.parse-name name)
    [(DnsNameOk parsed)
      (set! (array-ref turns size) (Turn parsed qtype reply))
      (+= size 1)]
    [_ (io.panic "invalid fixture question")]))

(define (finish) : unit
  (expect
    (and (= sent size) (= sent opened) (= closed opened) (= active 0))
    "exact query transcript and socket cleanup")
  (set! size 0)
  (set! sent 0)
  (set! opened 0)
  (set! closed 0)
  (set! rr-ttl 1)
  (set! first-close-tick 0)
  (set! stop-local? false)
  (set! local-probes 0)
  (set! clock-step 0)
  (set! after-close 0)
  (set! close-tick 0)
  (set! canceled? false)
  (set! cancel-before-commit? false)
  (set! post-close-checks 0)
  (set! expiry 10000))

(define (put-u32 [buffer : byte_buf.ByteBuf] [value : i64]) : byte_buf.ByteBuf
  (wire.push-u16 (wire.push-u16 buffer (shr value 16)) (bit-and value 65535)))

(define (put-name [buffer : byte_buf.ByteBuf] [name : (& wire.DnsName)]) : byte_buf.ByteBuf
  (for [index (iterator.range 0 name.len)]
    (set! buffer (byte_buf.push buffer (array-ref name.octets index))))
  buffer)

(define (header [turn : (& Turn)] [flags : i64] [an : i64] [ns : i64]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf
      (wire.push-u16 (byte_buf.with-capacity 128) (+ 1023 active))]
    (set! out (wire.push-u16 out flags))
    (set! out (wire.push-u16 out 1))
    (set! out (wire.push-u16 out an))
    (set! out (wire.push-u16 out ns))
    (set! out (wire.push-u16 out 0))
    (wire.push-u16
      (wire.push-u16 (put-name out (& turn.name)) (cast turn.qtype : i64))
      1)))

(define (rr-prefix [buffer : byte_buf.ByteBuf] [kind : i64] [size : i64]) : byte_buf.ByteBuf
  (wire.push-u16
    (put-u32 (wire.push-u16 (wire.push-u16 buffer kind) 1) rr-ttl)
    size))

(define (answer-rr [buffer : byte_buf.ByteBuf] [qtype : u16]) : byte_buf.ByteBuf
  (if (= qtype 1)
    (put-u32 (rr-prefix buffer 1 4) 0xc0000207)
    (let
      [out : byte_buf.ByteBuf (put-u32 (rr-prefix buffer 28 16) 0x20010db8)]
      (put-u32 (put-u32 (put-u32 out 0) 0) 7))))

(define (alias-rr [buffer : byte_buf.ByteBuf] [target : (& str)]) : byte_buf.ByteBuf
  (match (wire.parse-name target)
    [(DnsNameOk name) (put-name (rr-prefix buffer 5 name.len) (& name))]
    [_ (io.panic "invalid fixture alias")]))

(define (negative-soa [buffer : byte_buf.ByteBuf]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf
      (wire.push-u16 (rr-prefix (byte_buf.push buffer 0) 6 22) 0)]
    (for [_index (iterator.range 0 5)]
      (set! out (put-u32 out 1)))
    out))

(define (packet [turn : (& Turn)]) : byte_buf.ByteBuf
  (match turn.reply
    [(Addresses)
      (answer-rr (wire.push-u16 (header turn 0x8180 1 0) 0xc00c) turn.qtype)]
    [(UnspecifiedV4)
      (put-u32
        (rr-prefix (wire.push-u16 (header turn 0x8180 1 0) 0xc00c) 1 4)
        0)]
    [(TwoV4Addresses)
      (let
        [out : byte_buf.ByteBuf
          (answer-rr (wire.push-u16 (header turn 0x8180 2 0) 0xc00c) 1)]
        (put-u32 (rr-prefix (wire.push-u16 out 0xc00c) 1 4) 0xc0000208))]
    [(NameAbsent) (negative-soa (header turn 0x8183 0 1))]
    [(TypeAbsent) (negative-soa (header turn 0x8180 0 1))]
    [(AliasFirst)
      (alias-rr
        (wire.push-u16 (header turn 0x8180 1 0) 0xc00c)
        "terminal.test.")]
    [(AliasSecond)
      (alias-rr (wire.push-u16 (header turn 0x8180 1 0) 0xc00c) "other.test.")]
    [(AliasVia)
      (alias-rr (wire.push-u16 (header turn 0x8180 1 0) 0xc00c) "via.test.")]
    [(AliasSearch)
      (alias-rr (wire.push-u16 (header turn 0x8180 1 0) 0xc00c) "box.b.")]
    [(AliasDenied)
      (negative-soa
        (alias-rr
          (wire.push-u16 (header turn 0x8183 1 1) 0xc00c)
          "terminal.test."))]
    [(ServerError) (header turn 0x8182 0 0)]
    [(Refusal) (header turn 0x8185 0 0)]
    [(BadPacket) (byte_buf.push (header turn 0x8180 1 0) 0xc0)]
    [_ (io.panic "no response packet for transport error")]))

(define (check-question
  [buffer : (& buffer byte_buf.ByteBuf)]
  [turn : (& Turn)]) : unit
  (let
    [bytes : (& buffer bytes) (byte_buf.as-bytes buffer)]
    [end : i64 (+ 12 turn.name.len)]
    (expect
      (and
        (>= buffer.len (+ end 4))
        (= (wire.u16-at bytes 0) (cast (+ 1023 active) : u16))
        (= (wire.u16-at bytes end) turn.qtype))
      "exact query ID and family order")
    (for [index (iterator.range 0 turn.name.len)]
      (expect
        (=
          (byte_buf.ref buffer (+ 12 index))
          (array-ref turn.name.octets index))
        "exact search candidate order"))))

(define (fill-packet! [buffer : (&mut byte_buf.ByteBuf)] [turn : (& Turn)]) : i64
  (let
    [out : byte_buf.ByteBuf (packet turn)]
    (for [index (iterator.range 0 out.len)]
      (set! (array-ref buffer.slots index) (byte_buf.ref (& out) index)))
    out.len))

(define (dispatch
  [_context : i64]
  [request : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (let
    [step : net.NetStep
      (match request.operation
        [(Create)
          (expect
            (and (= active 0) (< opened size) (= request.kind (Datagram)))
            "expected one connected datagram owner")
          (+= opened 1)
          (set! active opened)
          (Created active)]
        [(Close)
          (expect
            (and (> active 0) (= active request.token))
            "close owner once")
          (set! active 0)
          (+= closed 1)
          (when
            (and (= closed 1) (> first-close-tick 0))
            (set! tick first-close-tick))
          (when (= closed after-close) (set! canceled? true))
          (when (and (= closed size) (> close-tick 0)) (set! tick close-tick))
          (Complete)]
        [(ConnectDatagram)
          (set! peer request.address)
          (Complete)]
        [(Preflight) (Complete)]
        [(LocalAddress)
          (Endpoint
            (V4 (net.SocketAddrV4 (ip.ipv4 192 0 2 111) (+ 49152 active))))]
        [(PeerAddress) (Endpoint peer)]
        [(Send)
          (expect (< sent size) "unexpected DNS I/O")
          (check-question (& buffer) (& (array-ref turns sent)))
          (+= sent 1)
          (Data buffer.len false)]
        [(Receive)
          (match (array-ref turns (- sent 1)).reply
            [(Failure)
              (Failed (net.NetError (NetworkUnreachable) (LinuxErrno) 101))]
            [(WorkLimit) (Failed (net.error (WorkExhausted)))]
            [(LostCapability) (Failed (net.error (UnsupportedCapability)))]
            [(Late) (Failed (net.error (TimedOut)))]
            [_
              (Data
                (with-scratch
                  (fill-packet! (&mut buffer) (& (array-ref turns (- sent 1)))))
                false)])]
        [_ (io.panic "unexpected adapter operation")])]
    (net.NetReply step buffer 1)))

(define (prepared [hosts : (& str)] [settings : (& str)]) : config.ResolverConfigResult
  (config.parse-linux
    (byte_buf.str-as-bytes hosts)
    (byte_buf.str-as-bytes settings)))

(define (open [hosts : (& str)] [settings : (& str)] [generation : i64]) : resolver.Resolver
  (match (resolver.open (prepared hosts settings) generation)
    [(Opened state) state]
    [_ (io.panic "expected normalized fixture snapshot")]))

(define (run
  [state : (&mut resolver.Resolver)]
  [name : (& str)]
  [family : policy.FamilyPolicy]
  [work : i64]
  [online? : bool]) : resolver.ResolveResult
  (resolver.resolve!
    state
    name
    (resolver.Request family expiry work)
    (query.Runtime
      0
      now
      canceled
      (if online?
        (ConnectedTransport (net.NetAdapter 0 now dispatch) entropy)
        (NoTransport)))))

(define (error-text [error : resolver.ResolveError]) : String
  (match error
    [(InvalidName _) "invalid name"]
    [(ConfigUnavailable _) "config unavailable"]
    [(ConfigMalformed _) "config malformed"]
    [(InvalidRequest) "invalid request"]
    [(NoServers) "no servers"]
    [(NotFound) "not found"]
    [(NoData) "no data"]
    [(Timeout) "timeout"]
    [(Canceled) "canceled"]
    [(Network _) "network"]
    [(Refused) "refused"]
    [(ServerFailure) "server failure"]
    [(MalformedResponse) "malformed response"]
    [(LimitExceeded) "limit exceeded"]
    [(EntropyUnavailable) "entropy unavailable"]
    [(ClockUnavailable) "clock unavailable"]
    [(TransportUnavailable _) "transport unavailable"]))

(define (expect-socket-error
  [actual : query.SocketFailure]
  [wanted : query.SocketFailure]) : unit
  (match actual
    [(NoSocketFailure)
      (match wanted
        [(NoSocketFailure) unit]
        [_ (io.panic "missing socket error detail")])]
    [(SocketError error)
      (match wanted
        [(SocketError expected)
          (expect
            (and
              (= error.kind expected.kind)
              (= error.domain expected.domain)
              (= error.code expected.code))
            "unchanged bounded socket error detail")]
        [_ (io.panic "unexpected socket error detail")])]))

(define (expect-error
  [result : resolver.ResolveResult]
  [wanted : resolver.ResolveError]) : unit
  (match result
    [(ResolveFailed actual)
      (let
        [observed : String (error-text actual)]
        [expected : String (error-text wanted)]
        (unless
          (string.eq (& observed) (& expected))
          (io.println "observed {}, expected {}" observed expected)
          (io.panic "public resolver category"))
        (match wanted
          [(or (Network detail) (TransportUnavailable detail))
            (match actual
              [(or (Network error) (TransportUnavailable error))
                (expect-socket-error error detail)]
              [_ (io.panic "missing public transport category")])]
          [_ unit]))]
    [_ (io.panic "expected a resolver failure")]))

(define (expect-addresses
  [result : resolver.ResolveResult]
  [count : i64]
  [first-v6? : bool]) : unit
  (match result
    [(Resolved addresses)
      (expect (= addresses.len count) "bounded address count")
      (match (policy.address-ref (& addresses) 0)
        [(V4 _) (expect (not first-v6?) "first address IPv4")]
        [(V6 _) (expect first-v6? "first address IPv6")])]
    [_ (io.panic "expected a complete address result")]))

(define (local-cases) : unit
  (let
    [state : resolver.Resolver
      (open "192.0.2.7 box.test a.invalid localhost\n" "" 0)]
    (expect-addresses (run (&mut state) "192.0.2.8" (OnlyV4) 0 false) 1 false)
    (expect-addresses (run (&mut state) "::1" (OnlyV6) 0 false) 1 true)
    (expect-error (run (&mut state) "192.0.2.8" (OnlyV6) 0 false) (NoData))
    (expect-addresses
      (run (&mut state) "nested.LocalHost." (V6ThenV4) 0 false)
      2
      true)
    (expect-addresses (run (&mut state) "localhost" (OnlyV6) 0 false) 1 true)
    (expect-error (run (&mut state) "A.INVALID" (OnlyV4) 0 false) (NotFound))
    (expect-addresses (run (&mut state) "BOX.test." (OnlyV4) 0 false) 1 false)
    (expect-error (run (&mut state) "box.test" (OnlyV6) 0 false) (NoData))
    (expect-error (run (&mut state) "bare" (OnlyV4) 0 false) (NotFound))
    (match (run (&mut state) "bad..test" (OnlyV4) 0 false)
      [(ResolveFailed (InvalidName error))
        (expect (= error.offset 4) "invalid name offset")]
      [_ (io.panic "expected invalid name")])
    (expect-error (run (&mut state) "dns.test" (OnlyV4) 2 false) (NoServers))
    (set! canceled? true)
    (expect-error (run (&mut state) "localhost" (OnlyV4) 0 false) (Canceled))
    (set! canceled? false)
    (set! expiry tick)
    (expect-error (run (&mut state) "localhost" (OnlyV4) 0 false) (Timeout))
    (finish)))

(define (stop-after-planning) : unit
  (let
    [state : resolver.Resolver (open "192.0.2.7 box.test" "" 0)]
    (for [name (array "localhost" "a.invalid" "192.0.2.1" "box.test")]
      (set! stop-local? true)
      (expect-error (run (&mut state) (& name) (OnlyV6) 0 false) (Canceled))
      (finish)
      (set! tick 10)
      (set! expiry 11)
      (set! clock-step 1)
      (expect-error (run (&mut state) (& name) (OnlyV6) 0 false) (Timeout))
      (finish))
    (set! tick 10)))

(define (receipt-expiry) : unit
  (let
    [state : resolver.Resolver (open "" "nameserver 192.0.2.1" 0)]
    (turn "alias.test." 1 (AliasFirst))
    (turn "terminal.test." 1 (Addresses))
    (set! first-close-tick 610)
    (expect-addresses (run (&mut state) "alias.test" (OnlyV4) 2 true) 1 false)
    (finish)
    (set! tick 1009)
    (expect-addresses (run (&mut state) "alias.test" (OnlyV4) 0 false) 1 false)
    (set! tick 1010)
    (expect-error
      (run (&mut state) "alias.test" (OnlyV4) 0 true)
      (LimitExceeded))
    (turn "missing.test." 1 (NameAbsent))
    (set! close-tick 1500)
    (expect-error (run (&mut state) "missing.test" (OnlyV4) 1 true) (NotFound))
    (finish)
    (set! tick 2010)
    (expect-error
      (run (&mut state) "missing.test" (OnlyV6) 0 true)
      (LimitExceeded))
    (turn "zero.test." 1 (Addresses))
    (set! rr-ttl 0)
    (expect-addresses (run (&mut state) "zero.test" (OnlyV4) 1 true) 1 false)
    (finish)
    (expect-error
      (run (&mut state) "zero.test" (OnlyV4) 0 true)
      (LimitExceeded))
    (turn "slow.test." 1 (AliasFirst))
    (turn "terminal.test." 1 (Addresses))
    (set! first-close-tick 2610)
    (set! close-tick 3010)
    (expect-addresses (run (&mut state) "slow.test" (OnlyV4) 2 true) 1 false)
    (finish)
    (expect-error
      (run (&mut state) "slow.test" (OnlyV4) 0 true)
      (LimitExceeded))
    (set! tick 10)))

(define (cache-and-reload) : unit
  (let
    [state : resolver.Resolver (open "" "nameserver 192.0.2.1\n" 7)]
    [independent : resolver.Resolver (open "" "nameserver 192.0.2.1\n" 7)]
    (turn "dual.test." 28 (Addresses))
    (turn "dual.test." 1 (TypeAbsent))
    (expect-addresses (run (&mut state) "DUAL.test" (V6ThenV4) 2 true) 1 true)
    (finish)
    (expect-addresses (run (&mut state) "dual.test." (V4ThenV6) 0 false) 1 true)
    (expect-error
      (run (&mut independent) "dual.test." (OnlyV6) 0 true)
      (LimitExceeded))
    (let
      [error : config.ConfigError
        (config.ConfigError (ConfigAdapters) 0 0 (ConfigAdapterOutOfMemory) 8)]
      (match (resolver.open (ResolverConfigErr error) 0)
        [(OpenFailed (ConfigUnavailable detail))
          (match detail.kind
            [(ConfigAdapterOutOfMemory)
              (expect (= detail.host-code 8) "open preserves adapter status")]
            [_ (io.panic "lost adapter error kind")])]
        [_ (io.panic "adapter failure misclassified on open")])
      (match (resolver.reload! (&mut state) (ResolverConfigErr error))
        [(ReloadFailed (ConfigUnavailable detail))
          (match detail.kind
            [(ConfigAdapterOutOfMemory)
              (expect (= detail.host-code 8) "reload preserves adapter status")]
            [_ (io.panic "lost adapter error kind")])]
        [_ (io.panic "adapter failure misclassified on reload")]))
    ;; Malformed lines are skipped, so a whole-input bound exercises the
    ;; atomic failed reload.
    (let
      [long-line : byte_buf.ByteBuf (byte_buf.with-capacity 8193)]
      [index : i64 0]
      (while (< index 8193)
        (set! long-line (byte_buf.push long-line (cast 35 : u8)))
        (set! index (+ index 1)))
      (match (resolver.reload!
        (&mut state)
        (config.parse-linux
          (byte_buf.str-as-bytes "")
          (byte_buf.as-bytes (& long-line))))
        [(ReloadFailed (ConfigMalformed error))
          (match error.kind
            [(ConfigLineTooLong)
              (expect
                (and (= error.offset 8192) (= error.line 1))
                "line bound source location")]
            [_ (io.panic "expected line bound rejection")])]
        [_ (io.panic "expected atomic malformed reload failure")]))
    (let
      [servers : (Array config.Nameserver 1)
        (array (config.Nameserver (V4 (ip.ipv4 0 0 0 0)) 53 0))]
      [suffixes : (Array String 0) (make-array String 0)]
      (match (resolver.reload!
        (&mut state)
        (config.from-explicit
          (slice-view servers 0 1)
          (slice-view suffixes 0 0)
          (byte_buf.str-as-bytes "")
          1000))
        [(ReloadFailed (ConfigMalformed error))
          (match error.kind
            [(ConfigUnspecifiedServer) unit]
            [_ (io.panic "expected unspecified nameserver rejection")])]
        [_ (io.panic "expected atomic unusable reload failure")]))
    (expect
      (= (resolver.generation (& state)) 7)
      "failed reload preserves generation")
    (expect-addresses (run (&mut state) "dual.test." (OnlyV6) 0 false) 1 true)
    (set! tick 1010)
    (turn "dual.test." 28 (Addresses))
    (expect-addresses (run (&mut state) "dual.test." (OnlyV6) 1 true) 1 true)
    (finish)
    (match (resolver.reload! (&mut state) (prepared "192.0.2.33 box.test\n" ""))
      [(Reloaded) unit]
      [_ (io.panic "expected reload publication")])
    (expect (= (resolver.generation (& state)) 8) "published generation")
    (expect-addresses (run (&mut state) "box.test" (OnlyV4) 0 false) 1 false)
    (expect-error (run (&mut state) "dual.test." (OnlyV6) 0 false) (NoServers))
    (set! tick 10)
    (finish)))

(define (generation-overflow) : unit
  (let
    [state : resolver.Resolver
      (open "" "nameserver 192.0.2.1\n" 9223372036854775807)]
    (turn "max.test." 1 (Addresses))
    (expect-addresses (run (&mut state) "max.test." (OnlyV4) 1 true) 1 false)
    (finish)
    (match (resolver.reload! (&mut state) (prepared "" ""))
      [(ReloadFailed (LimitExceeded)) unit]
      [_ (io.panic "expected checked generation overflow")])
    (match (resolver.reload!
      (&mut state)
      (ResolverConfigErr
        (config.ConfigError (ConfigResolv) 0 0 (ConfigUnavailable) 13)))
      [(ReloadFailed (ConfigUnavailable error))
        (expect (= error.host-code 13) "bounded configuration host detail")]
      [_ (io.panic "expected configuration unavailable")])
    (expect
      (= (resolver.generation (& state)) 9223372036854775807)
      "old generation intact")
    (expect-addresses (run (&mut state) "max.test." (OnlyV4) 0 false) 1 false)
    (expect-error
      (run (&mut state) "next.test." (OnlyV4) 0 true)
      (LimitExceeded))
    (finish)))

(define (search-and-rollback) : unit
  (let
    [state : resolver.Resolver
      (open "" "nameserver 192.0.2.1\nsearch first second third\n" 0)]
    (turn "box.first." 1 (NameAbsent))
    (turn "box.second." 1 (TypeAbsent))
    (turn "box.second." 28 (TypeAbsent))
    (turn "box.third." 1 (ServerError))
    (turn "box.third." 1 (ServerError))
    (expect-error (run (&mut state) "box" (V4ThenV6) 5 true) (ServerFailure))
    (finish)
    (turn "box.first." 1 (NameAbsent))
    (turn "box.second." 1 (TypeAbsent))
    (turn "box.second." 28 (TypeAbsent))
    (turn "box.third." 1 (NameAbsent))
    (expect-error (run (&mut state) "box" (V4ThenV6) 4 true) (NoData))
    (finish)
    (expect-error (run (&mut state) "box" (V6ThenV4) 0 false) (NoData))
    (expect-error (run (&mut state) "box.first." (V4ThenV6) 0 false) (NotFound))
    (turn "print.first." 1 (Addresses))
    (turn "print.first." 28 (Addresses))
    (expect-addresses (run (&mut state) "print" (V4ThenV6) 2 true) 2 false)
    (finish)))

(define (saturate-staging) : unit
  (let
    [state : resolver.Resolver
      (open "" "nameserver 192.0.2.1\nsearch a b c d e f\n" 0)]
    [suffixes : (Array String 6)
      (array "n.a." "n.b." "n.c." "n.d." "n.e." "n.f.")]
    (for [index (iterator.range 0 6)]
      (turn (& (array-ref suffixes index)) 28 (TypeAbsent))
      (turn (& (array-ref suffixes index)) 1 (TypeAbsent)))
    (expect-error (run (&mut state) "n" (V6ThenV4) 12 true) (NoData))
    (finish)
    (expect-error (run (&mut state) "n" (V4ThenV6) 0 false) (NoData))
    (finish)))

(define (staged-terminal) : unit
  (let
    [state : resolver.Resolver (open "" "nameserver 192.0.2.1\nsearch a b\n" 0)]
    (turn "box.a." 1 (AliasSearch))
    (turn "box.b." 1 (TypeAbsent))
    ;; The second candidate reads the terminal entry from the current log.
    (expect-error (run (&mut state) "box" (OnlyV4) 2 true) (NoData))
    (finish)
    (expect-error (run (&mut state) "box.b" (OnlyV4) 0 false) (NoData))
    (expect-error (run (&mut state) "box.a" (OnlyV4) 0 true) (LimitExceeded))
    (finish)))

(define (final-commit-check) : unit
  (let
    [state : resolver.Resolver (open "" "nameserver 192.0.2.1\n" 0)]
    (turn "last.test." 1 (Addresses))
    (set! cancel-before-commit? true)
    (expect-error (run (&mut state) "last.test" (OnlyV4) 1 true) (Canceled))
    (expect
      (= post-close-checks 2)
      "cancel after question cleanup, before publication")
    (finish)
    (turn "last.test." 1 (Addresses))
    (expect-addresses (run (&mut state) "last.test" (OnlyV4) 1 true) 1 false)
    (finish)))

(define (negative-keys) : unit
  (let
    [state : resolver.Resolver (open "" "nameserver 192.0.2.1\nsearch a b\n" 0)]
    (turn "box.a." 1 (TypeAbsent))
    (turn "box.a." 28 (NameAbsent))
    (turn "box.b." 1 (NameAbsent))
    (expect-error (run (&mut state) "box" (V4ThenV6) 3 true) (NotFound))
    (finish)
    (expect-error (run (&mut state) "box.a" (OnlyV4) 0 false) (NotFound))
    (expect-error (run (&mut state) "box" (V6ThenV4) 0 false) (NotFound))
    (turn "alias.test." 1 (AliasDenied))
    (expect-error (run (&mut state) "alias.test" (V4ThenV6) 1 true) (NotFound))
    (finish)
    (expect-error
      (run (&mut state) "terminal.test" (OnlyV6) 0 false)
      (NotFound))
    (turn "alias.test." 1 (AliasDenied))
    (expect-error (run (&mut state) "alias.test" (OnlyV4) 1 true) (NotFound))
    (finish)))

(define (family-inconsistency) : unit
  (let
    [state : resolver.Resolver (open "" "nameserver 192.0.2.1\n" 0)]
    (turn "same.test." 1 (Addresses))
    (turn "same.test." 28 (NameAbsent))
    (expect-error
      (run (&mut state) "same.test" (V4ThenV6) 2 true)
      (ServerFailure))
    (finish)
    (turn "same.test." 1 (Addresses))
    (expect-addresses (run (&mut state) "same.test" (OnlyV4) 1 true) 1 false)
    (finish)
    (turn "same.test." 28 (NameAbsent))
    (expect-error
      (run (&mut state) "same.test" (OnlyV6) 1 true)
      (ServerFailure))
    (finish)
    (expect-addresses (run (&mut state) "same.test" (OnlyV4) 0 false) 1 false)
    (turn "alias.test." 1 (AliasFirst))
    (turn "terminal.test." 1 (Addresses))
    (turn "alias.test." 28 (AliasSecond))
    (turn "other.test." 28 (TypeAbsent))
    (expect-error
      (run (&mut state) "alias.test" (V4ThenV6) 4 true)
      (ServerFailure))
    (finish)
    (turn "alias.test." 1 (AliasFirst))
    (turn "terminal.test." 1 (Addresses))
    (expect-addresses (run (&mut state) "alias.test" (OnlyV4) 2 true) 1 false)
    (finish)
    (turn "terminal.test." 28 (NameAbsent))
    (expect-error
      (run (&mut state) "terminal.test" (OnlyV6) 1 true)
      (ServerFailure))
    (finish)
    (turn "alias.test." 28 (AliasVia))
    (turn "via.test." 28 (AliasFirst))
    (turn "terminal.test." 28 (Addresses))
    (expect-error
      (run (&mut state) "alias.test" (V4ThenV6) 3 true)
      (ServerFailure))
    (finish)
    (turn "alias.test." 28 (AliasFirst))
    (turn "terminal.test." 28 (TypeAbsent))
    (expect-addresses (run (&mut state) "alias.test" (V4ThenV6) 2 true) 1 false)
    (finish)
    (expect-addresses (run (&mut state) "alias.test" (OnlyV4) 0 false) 1 false)
    (finish)))

(define (transient-case
  [reply : Reply]
  [wanted : resolver.ResolveError]
  [tries : i64]) : unit
  (let
    [state : resolver.Resolver (open "" "nameserver 192.0.2.1\n" 0)]
    (turn "pair.test." 1 (Addresses))
    (for [_index (iterator.range 0 tries)]
      (turn "pair.test." 28 reply))
    (expect-error (run (&mut state) "pair.test" (V4ThenV6) 3 true) wanted)
    (finish)
    (turn "pair.test." 1 (Addresses))
    (expect-addresses (run (&mut state) "pair.test" (OnlyV4) 1 true) 1 false)
    (finish)))

(define (budget-and-stop-cases) : unit
  (let
    [state : resolver.Resolver
      (open "" "nameserver 192.0.2.1\nsearch first second\n" 0)]
    (expect-error
      (run (&mut state) "box" (OnlyV4) 1 false)
      (TransportUnavailable (NoSocketFailure)))
    (set! entropy-ok? false)
    (expect-error (run (&mut state) "box" (OnlyV4) 1 true) (EntropyUnavailable))
    (set! entropy-ok? true)
    (set! tick -1)
    (expect-error (run (&mut state) "box" (OnlyV4) 1 true) (ClockUnavailable))
    (set! tick 10)
    (turn "box.first." 1 (NameAbsent))
    (expect-error (run (&mut state) "box" (OnlyV4) 1 true) (LimitExceeded))
    (finish)
    (turn "box.first." 1 (NameAbsent))
    (set! after-close 1)
    (expect-error (run (&mut state) "box" (OnlyV4) 2 true) (Canceled))
    (finish)
    (turn "box.first." 1 (NameAbsent))
    (set! close-tick expiry)
    (expect-error (run (&mut state) "box" (OnlyV4) 2 true) (Timeout))
    (finish)
    (set! tick 10000)
    (set! expiry 12000)
    (turn "box.first." 1 (NameAbsent))
    (turn "box.second." 1 (Addresses))
    (expect-addresses (run (&mut state) "box" (OnlyV4) 2 true) 1 false)
    (finish)
    (set! tick 10)))

(define (bare-socket-bytes) : i64
  (let
    [before : i64 (profile.alloc-live)]
    (match (net.udp-bind
      (net.NetAdapter 0 now dispatch)
      (V4 (net.SocketAddrV4 (ip.ipv4 0 0 0 0) 0))
      (net.NetLimits (Deadline expiry) canceled 1024))
      [(UdpOk socket)
        (with
          ([owned socket net.cleanup-udp-socket])
          (expect
            (net.status-ok? (net.udp-close! (&mut owned)))
            "control socket close"))]
      [_ (io.panic "control socket bind")])
    (- (profile.alloc-live) before)))

(define (check-miss-allocations) : unit
  (let
    [state : resolver.Resolver (open "" "nameserver 192.0.2.1" 0)]
    (turn "alloc.test" 1 (Addresses))
    (let
      [control : i64 (bare-socket-bytes)]
      ;; The control exercises construction and close without sending a question.
      (expect (> control 0) "public bind allocates in caller arena")
      (set! size 0)
      (set! opened 0)
      (set! closed 0)
      (for [pass (iterator.range 0 64)]
        (let
          [positive? : bool (= (% pass 2) 0)]
          (turn
            "alloc.test"
            1
            (if positive?
              (Addresses)
              (LostCapability)))
          (set! rr-ttl 0)
          (let
            [before : i64 (profile.alloc-live)]
            (if positive?
              (expect-addresses
                (run (&mut state) "alloc.test" (OnlyV4) 1 true)
                1
                false)
              (expect-error
                (run (&mut state) "alloc.test" (OnlyV4) 1 true)
                (TransportUnavailable
                  (SocketError (net.error (UnsupportedCapability))))))
            (expect
              (= (profile.alloc-live) before)
              "a DNS miss releases all exchange storage"))
          (finish))))))

(define (open-and-reload-on-worker [generation : i64]) : i64
  (let
    [state (open "" "nameserver 192.0.2.53" generation)]
    (match (resolver.reload! (&mut state) (prepared "" "nameserver 192.0.2.54"))
      [(Reloaded) (resolver.generation (& state))]
      [_ (io.panic "worker reload")])))

(define (worker-stack) : unit
  (match (unsafe
    (thread.spawn open-and-reload-on-worker 41))
    [(ThreadSpawnOk handle)
      (match (unsafe
        (thread.join handle))
        [(ThreadJoinOk result) (expect (= result 42) "worker generation")]
        [_ (io.panic "worker join")])]
    [_ (io.panic "worker spawn")]))

(define (main) : i64
  (expect
    (=
      (+
        (comptime (size-of (type cache.Cache)))
        (-
          (-
            (comptime (size-of (type resolver.Resolver)))
            (comptime (size-of (type config.ResolverConfig))))
          (comptime (size-of (type i64)))))
      262144)
    "cache backing plus its owner in Resolver")
  (worker-stack)
  (local-cases)
  (stop-after-planning)
  (receipt-expiry)
  (cfg compile-profile (check-miss-allocations))
  (cache-and-reload)
  (generation-overflow)
  (search-and-rollback)
  (saturate-staging)
  (negative-keys)
  (staged-terminal)
  (final-commit-check)
  (family-inconsistency)
  (transient-case (ServerError) (ServerFailure) 2)
  (transient-case (Refusal) (Refused) 2)
  (transient-case (BadPacket) (MalformedResponse) 2)
  (transient-case
    (Failure)
    (Network (SocketError (net.NetError (NetworkUnreachable) (LinuxErrno) 101)))
    2)
  (transient-case (Late) (Timeout) 2)
  (transient-case (WorkLimit) (LimitExceeded) 2)
  (transient-case
    (LostCapability)
    (TransportUnavailable (SocketError (net.error (UnsupportedCapability))))
    1)
  (budget-and-stop-cases)
  42)