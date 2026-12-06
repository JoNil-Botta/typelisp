;# Fake-clock and fake-NetAdapter tests for stdlib.net.http_connector and
;# HttpExchangeTcpStream in stdlib.net.http_exchange.
(import net_resolver as dns)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_head_codec as head)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_trailer_policy as trailer_policy)
(import stdlib.net.http_types as http)
(import stdlib.net.resolver)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)
(import stdlib.net.url)
(import stdlib.string)

(defenum Scenario
  (Success)
  (RefuseFirst)
  (RefuseAll)
  (ConnectTimeout)
  (CancelOnConnect)
  (ClockAfterDns)
  (ClockBackAfterDns)
  (ClockAfterConnect)
  (HttpGetOk)
  (HttpUploadEarlyResponse)
  (HttpUploadBackpressure)
  (HttpIdleReady)
  (HttpIdleClosed)
  (HttpIdleUnexpectedData)
  (HttpReadTimeout)
  (HttpBodyIdleTimeout)
  (HttpZeroProgressWrite))

(define scenario : Scenario
  (Success))
(define tick : i64
  100)
(define canceled? : bool
  false)
(define creates : i64
  0)
(define closes : i64
  0)
(define dns-creates : i64
  0)
(define live : i64
  0)
(define last-connect-deadline : i64
  -1)
(define last-read-deadline : i64
  -1)
(define last-write-deadline : i64
  -1)
(define last-peer : net.SocketAddr
  (net.empty-address))
(define rx-payload : String
  "")
(define rx-offset : i64
  0)
(define tx-bytes : i64
  0)
(define upload-writes-blocked : i64
  0)
(define backpressure-blocks-remaining : i64
  0)
(define fail-next-now : i64
  0)
(define back-next-now : i64
  0)

(define (expect [ok? : bool] [message : (& str)]) : unit
  (unless ok? (io.panic message)))

(define (reset! [next : Scenario]) : unit
  (expect (= live 0) "stream leaked before scenario reset")
  (set! scenario next)
  (set! tick 100)
  (set! canceled? false)
  (set! creates 0)
  (set! closes 0)
  (set! dns-creates 0)
  (set! last-connect-deadline -1)
  (set! last-read-deadline -1)
  (set! last-write-deadline -1)
  (set! last-peer (net.empty-address))
  (set! rx-payload "")
  (set! rx-offset 0)
  (set! tx-bytes 0)
  (set! upload-writes-blocked 0)
  (set! backpressure-blocks-remaining 0)
  (set! fail-next-now 0)
  (set! back-next-now 0))

(define (now [_context : i64]) : i64
  (when
    (> fail-next-now 0)
    (-= fail-next-now 1)
    (when (= fail-next-now 0) (return -1)))
  (when
    (> back-next-now 0)
    (-= back-next-now 1)
    (when (= back-next-now 0) (return (- tick 5))))
  tick)

(define (canceled) : bool
  canceled?)

(define (deadline-ms [d : net.NetDeadline]) : i64
  (match d
    [(NoDeadline) -1]
    [(Deadline ms) ms]))

(define (copy-rx [buf : byte_buf.ByteBuf] [max-count : i64]) : (Tuple
    byte_buf.ByteBuf
    i64)
  (let
    [total : i64 (string.string-length rx-payload)]
    [avail : i64 (- total rx-offset)]
    [n : i64
      (if (< avail max-count)
        avail
        max-count)]
    (for [i (iterator.range 0 n)]
      (set!
        (array-ref buf.slots i)
        (cast (string.string-ref rx-payload (+ rx-offset i)) : u8)))
    (set! buf.len n)
    (set! rx-offset (+ rx-offset n))
    (tuple buf n)))

(define (dispatch
  [ctx : i64]
  [req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (when
    (= req.kind (Datagram))
    (when (= req.operation (Create)) (+= dns-creates 1))
    (when
      (= req.operation (Close))
      (+= tick 15)
      (when (= scenario (ClockAfterDns)) (set! fail-next-now 3))
      (when (= scenario (ClockBackAfterDns)) (set! back-next-now 3)))
    (return (dns.dispatch ctx req buffer)))
  (match req.operation
    [(Create)
      (expect (= live 0) "previous TCP stream closed before next attempt")
      (set! last-peer req.address)
      (set! last-connect-deadline (deadline-ms req.limits.deadline))
      (+= creates 1)
      (set! live creates)
      (when (= scenario (CancelOnConnect)) (set! canceled? true))
      (when (= scenario (ClockAfterConnect)) (set! fail-next-now 2))
      (let
        [step : net.NetStep
          (cond
            [(and (= scenario (RefuseFirst)) (= creates 1))
              (net.PendingConnect live)]
            [(or (= scenario (RefuseAll)) (= scenario (ConnectTimeout)))
              (net.PendingConnect live)]
            [else (net.Created live)])]
        (net.NetReply step buffer 1))]
    [(FinishConnect)
      (expect (= live req.token) "finish connect active token")
      (cond
        [(= scenario (ConnectTimeout)) (net.NetReply (net.Blocked) buffer 1)]
        [else
          (net.NetReply
            (net.Failed (net.error (net.ConnectionRefused)))
            buffer
            1)])]
    [(WaitWrite)
      (+= tick req.value)
      (net.NetReply (net.Blocked) buffer 1)]
    [(WaitRead)
      (+= tick req.value)
      (net.NetReply (net.Blocked) buffer 1)]
    [(Write)
      (expect (= live req.token) "write active token")
      (set! last-write-deadline (deadline-ms req.limits.deadline))
      (cond
        [(= scenario (HttpZeroProgressWrite))
          (net.NetReply (net.Data 0 false) buffer 1)]
        [(and (= scenario (HttpUploadEarlyResponse)) (> tx-bytes 0))
          (+= upload-writes-blocked 1)
          (set!
            rx-payload
            "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 4\r\n\r\nstop")
          (set! rx-offset 0)
          (net.NetReply (net.Blocked) buffer 1)]
        [(and
          (= scenario (HttpUploadBackpressure))
          (> tx-bytes 0)
          (> backpressure-blocks-remaining 0))
          (-= backpressure-blocks-remaining 1)
          (+= upload-writes-blocked 1)
          (net.NetReply (net.Blocked) buffer 1)]
        [else
          (+= tx-bytes buffer.len)
          (net.NetReply (net.Data buffer.len false) buffer 1)])]
    [(Read)
      (expect (= live req.token) "read active token")
      (set! last-read-deadline (deadline-ms req.limits.deadline))
      (cond
        [(= scenario (HttpReadTimeout)) (net.NetReply (net.Blocked) buffer 1)]
        [(and
            (= scenario (HttpBodyIdleTimeout))
            (>= rx-offset (string.string-length rx-payload)))
          (net.NetReply (net.Blocked) buffer 1)]
        [(and
            (or
              (= scenario (HttpUploadEarlyResponse))
              (= scenario (HttpUploadBackpressure)))
            (= (string.string-length rx-payload) 0))
          (net.NetReply (net.Blocked) buffer 1)]
        [(< rx-offset (string.string-length rx-payload))
          (let
            [cap (array-length buffer.slots)]
            [copied (copy-rx buffer cap)]
            (net.NetReply
              (net.Data (tuple-ref copied 1) false)
              (tuple-ref copied 0)
              1))]
        [else (net.NetReply (net.Data 0 false) buffer 1)])]
    [(Peek)
      (expect (= live req.token) "peek active token")
      (match scenario
        [(HttpIdleReady) (net.NetReply (net.Blocked) buffer 1)]
        [(HttpIdleClosed) (net.NetReply (net.Data 0 false) buffer 1)]
        [(HttpIdleUnexpectedData)
          (set! (array-ref buffer.slots 0) 88)
          (set! buffer.len 1)
          (net.NetReply (net.Data 1 false) buffer 1)]
        [_ (net.NetReply (net.Blocked) buffer 1)])]
    [(Close)
      (expect (and (> live 0) (= live req.token)) "close live token once")
      (set! live 0)
      (+= closes 1)
      (net.NetReply (net.Complete) buffer 1)]
    [_ (io.panic "unexpected TCP operation")]))

(define (caps) : query.Capabilities
  (query.Capabilities (net.NetAdapter 0 now dispatch) dns.entropy canceled))

(define (parse-url [text : (& str)]) : url.HttpUrl
  (match (url.parse-http-url text (url.default-url-limits))
    [(HttpUrlOk u) u]
    [(HttpUrlErr _) (io.panic "test url parse failed")]))

(define (make-header [name : String] [value : String]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderValue (byte_buf.from-string value))
    (http.HttpHeaderPublic)))

(define (host-headers [host : String]) : http.HttpHeaders
  (http.headers-append (http.headers-empty) (make-header "host" host)))

(define (test-identity-and-deadlines) : unit
  (let
    [u1 (parse-url "http://example.test/a?secret=1")]
    [u2 (parse-url "http://example.test:80/b")]
    [u3 (parse-url "http://example.test:8080/a")]
    [o1 (url.http-url-origin (& u1))]
    [o2 (url.http-url-origin (& u2))]
    [o3 (url.http-url-origin (& u3))]
    [pol (connector.HttpPlainTcp)]
    [id1 (connector.transport-identity (& o1) (& pol))]
    [id2 (connector.transport-identity (& o2) (& pol))]
    [id3 (connector.transport-identity (& o3) (& pol))]
    [id1-copy (connector.clone-transport-identity (& id1))]
    (expect
      (string.eq
        (connector.transport-identity-origin-key (& id1))
        "http://example.test:80")
      "canonical origin key")
    (expect
      (string.eq (connector.transport-identity-policy-key (& id1)) "plain-tcp")
      "plain-tcp policy key")
    (expect
      (string.eq
        (connector.transport-identity-key (& id1))
        "plain-tcp|http://example.test:80")
      "combined identity key")
    (expect
      (connector.transport-identity-eq? (& id1) (& id2))
      "default port matches explicit 80")
    (expect
      (connector.transport-identity-eq? (& id1) (& id1-copy))
      "cloned identity equals original")
    (expect
      (not (connector.transport-identity-eq? (& id1) (& id3)))
      "different ports have distinct identity")
    (match (connector.transport-identity-transport (& id1))
      [(HttpBodyPlainTransport) unit]
      [_ (io.panic "expected plain transport")]))
  (let
    [d (connector.default-phase-deadlines)]
    (expect (connector.phase-deadlines-valid? (& d)) "default deadlines valid")
    (let
      [bad-dns
        (connector.HttpPhaseDeadlines
          0
          10
          10
          10
          10
          10
          (connector.HttpNoOverallDeadline))]
      [bad-conn
        (connector.HttpPhaseDeadlines
          10
          0
          10
          10
          10
          10
          (connector.HttpNoOverallDeadline))]
      [bad-wr
        (connector.HttpPhaseDeadlines
          10
          10
          0
          10
          10
          10
          (connector.HttpNoOverallDeadline))]
      [bad-hd
        (connector.HttpPhaseDeadlines
          10
          10
          10
          0
          10
          10
          (connector.HttpNoOverallDeadline))]
      [bad-idle
        (connector.HttpPhaseDeadlines
          10
          10
          10
          10
          0
          10
          (connector.HttpNoOverallDeadline))]
      [bad-body
        (connector.HttpPhaseDeadlines
          10
          10
          10
          10
          10
          0
          (connector.HttpNoOverallDeadline))]
      [bad-ov
        (connector.HttpPhaseDeadlines
          10
          10
          10
          10
          10
          10
          (connector.HttpOverallDurationMs 0))]
      [bad-abs
        (connector.HttpPhaseDeadlines
          10
          10
          10
          10
          10
          10
          (connector.HttpOverallAbsoluteMs -1))]
      (expect
        (not (connector.phase-deadlines-valid? (& bad-dns)))
        "reject dns=0")
      (expect
        (not (connector.phase-deadlines-valid? (& bad-conn)))
        "reject connect=0")
      (expect
        (not (connector.phase-deadlines-valid? (& bad-wr)))
        "reject write=0")
      (expect
        (not (connector.phase-deadlines-valid? (& bad-hd)))
        "reject header=0")
      (expect
        (not (connector.phase-deadlines-valid? (& bad-idle)))
        "reject body-idle=0")
      (expect
        (not (connector.phase-deadlines-valid? (& bad-body)))
        "reject body-overall=0")
      (expect
        (not (connector.phase-deadlines-valid? (& bad-ov)))
        "reject overall duration=0")
      (expect
        (not (connector.phase-deadlines-valid? (& bad-abs)))
        "reject overall abs<0"))
    (expect
      (= (connector.saturating-add-ms -1 50) 50)
      "negative base clamped in saturating-add-ms")
    (expect
      (= (connector.saturating-add-ms 50 -1) 50)
      "negative delta clamped in saturating-add-ms")
    (expect
      (=
        (connector.saturating-add-ms 9223372036854775800 100)
        9223372036854775807)
      "positive overflow saturates in saturating-add-ms")
    (let
      [d2
        (connector.HttpPhaseDeadlines
          50
          40
          30
          25
          15
          100
          (connector.HttpOverallDurationMs 80))]
      [ov (connector.resolve-overall-deadline (& d2) 1000)]
      [wr (connector.request-write-limits (& d2) 1010 ov canceled 64)]
      [hd (connector.response-header-limits (& d2) 1070 ov canceled 64)]
      [b-ov
        (connector.response-body-overall-deadline (& d2) 1020 (net.NoDeadline))]
      [b-step
        (connector.response-body-step-limits (& d2) 1050 b-ov ov canceled 64)]
      (expect
        (= (deadline-ms wr.deadline) 1040)
        "write deadline within overall")
      (expect
        (= (deadline-ms hd.deadline) 1080)
        "header deadline clamped to overall")
      (expect (= b-ov 1120) "body overall deadline")
      (expect
        (= (deadline-ms b-step.deadline) 1065)
        "body step uses idle deadline"))))

(define (test-https-rejected) : unit
  (let
    [state (dns.open "" "nameserver 192.0.2.1\n" 0)]
    [u (parse-url "https://secret.test:8443/private?token=supersecret#frag")]
    (reset! (Success))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr err)
        (expect
          (= err.phase (connector.HttpPhasePolicy))
          "https fails in policy phase")
        (expect
          (= err.kind (connector.UnsupportedTransport))
          "https unsupported transport")
        (expect
          (string.eq err.origin "https://secret.test:8443")
          "error carries canonical origin only without path/query/fragment")
        (expect
          (= err.retry-safety (connector.HttpRetryNotSafe))
          "https not retry-safe")
        (expect
          (= err.disposition (connector.HttpDispositionNotOpened))
          "no socket opened")]
      [(HttpConnectOk stream)
        (connector.close-connected-stream stream)
        (io.panic "https must fail closed")])
    (expect
      (and (= dns-creates 0) (= creates 0) (= closes 0))
      "https performs zero I/O")))

(define (test-literals-and-deadlines) : unit
  (let
    [state (dns.open "" "nameserver 192.0.2.1\n" 0)]
    (reset! (Success))
    (let
      [u4 (parse-url "http://127.0.0.1:8080/v4")]
      (match (connector.connect-url!
        (&mut state)
        (& u4)
        (connector.default-connector-config)
        (caps))
        [(HttpConnectOk stream)
          (expect (= dns-creates 0) "IPv4 literal skips DNS")
          (expect (= creates 1) "one TCP connect")
          (expect
            (=
              (net.address-family (connector.connected-stream-peer (& stream)))
              4)
            "IPv4 peer")
          (expect
            (=
              (net.socket-addr-port
                (connector.connected-stream-peer (& stream)))
              8080)
            "port 8080")
          (match (connector.connected-stream-transport (& stream))
            [(HttpBodyPlainTransport) unit]
            [_ (io.panic "expected plain transport")])
          (connector.close-connected-stream stream)]
        [(HttpConnectErr _) (io.panic "IPv4 literal connect failed")]))
    (expect (= closes 1) "IPv4 stream closed deterministically")
    (reset! (Success))
    (let
      [u6 (parse-url "http://[::1]:8081/v6")]
      (match (connector.connect-url!
        (&mut state)
        (& u6)
        (connector.default-connector-config)
        (caps))
        [(HttpConnectOk stream)
          (expect (= dns-creates 0) "IPv6 literal skips DNS")
          (expect
            (=
              (net.address-family (connector.connected-stream-peer (& stream)))
              6)
            "IPv6 peer")
          (expect
            (=
              (net.socket-addr-port
                (connector.connected-stream-peer (& stream)))
              8081)
            "port 8081")
          (connector.close-connected-stream stream)]
        [(HttpConnectErr _) (io.panic "IPv6 literal connect failed")])
      (expect (= closes 1) "IPv6 stream closed")
      (reset! (Success))
      (let
        [v4-only
          (connector.HttpConnectorConfig
            (connector.HttpPlainTcp)
            (policy.OnlyV4)
            (connector.default-phase-deadlines)
            8
            64
            1024
            1024)]
        (match (connector.connect-url! (&mut state) (& u6) v4-only (caps))
          [(HttpConnectErr err)
            (expect
              (= err.phase (connector.HttpPhaseDns))
              "v6 literal rejected by OnlyV4 in DNS")
            (expect (= err.kind (connector.DnsNoData)) "OnlyV4 -> DnsNoData")
            (expect (= creates 0) "no socket opened")]
          [(HttpConnectOk stream)
            (connector.close-connected-stream stream)
            (io.panic "OnlyV4 must reject IPv6 literal")])))
    ;; Distinct DNS and connect deadlines: DNS spends 15ms (tick 100 -> 115),
    ;; then connect gets its own 40ms budget (115 + 40 = 155), NOT 100 + 50.
    (reset! (Success))
    (dns.turn "distinct.test." 1 (Addresses))
    (let
      [u (parse-url "http://distinct.test:9000/x")]
      [cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.HttpPhaseDeadlines
            50
            40
            30
            20
            10
            100
            (connector.HttpNoOverallDeadline))
          4
          16
          64
          64)]
      (match (connector.connect-url! (&mut state) (& u) cfg (caps))
        [(HttpConnectOk stream)
          (let
            [ts (connector.connected-stream-timestamps (& stream))]
            (expect (= ts.started-ms 100) "started at 100")
            (expect (= ts.dns-completed-ms 115) "DNS completed at 115")
            (expect (= ts.connected-ms 115) "connected at 115")
            (expect
              (= last-connect-deadline 155)
              "connect received distinct 115+40 deadline"))
          (connector.close-connected-stream stream)]
        [(HttpConnectErr _) (io.panic "distinct deadline connect failed")])
      (dns.finish))
    ;; Overall deadline clamps connect deadline (100 + 30 = 130 < 115 + 40).
    (reset! (Success))
    (let
      [state2 (dns.open "" "nameserver 192.0.2.1\n" 0)]
      [u (parse-url "http://clamped.test:9000/x")]
      [cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.HttpPhaseDeadlines
            50
            40
            30
            20
            10
            100
            (connector.HttpOverallDurationMs 30))
          4
          16
          64
          64)]
      (dns.turn "clamped.test." 1 (Addresses))
      (match (connector.connect-url! (&mut state2) (& u) cfg (caps))
        [(HttpConnectOk stream)
          (expect
            (= last-connect-deadline 130)
            "overall deadline clamped connect to 130")
          (connector.close-connected-stream stream)]
        [(HttpConnectErr _) (io.panic "clamped deadline connect failed")])
      (dns.finish))
    ;; Connect timeout fails in HttpPhaseConnect and closes attempted socket.
    (reset! (ConnectTimeout))
    (let
      [u (parse-url "http://127.0.0.1:9001/timeout")]
      [cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.HttpPhaseDeadlines
            50
            25
            30
            20
            10
            100
            (connector.HttpNoOverallDeadline))
          4
          16
          64
          64)]
      (match (connector.connect-url! (&mut state) (& u) cfg (caps))
        [(HttpConnectErr err)
          (expect
            (= err.phase (connector.HttpPhaseConnect))
            "connect timeout phase")
          (expect (= err.kind (connector.TimedOut)) "connect timeout kind")
          (expect
            (= err.retry-safety (connector.HttpRetryBeforeRequestBytes))
            "retry-safe")
          (expect
            (= err.disposition (connector.HttpDispositionClosed))
            "attempted socket closed")
          (expect (= creates 1) "attempted once")
          (expect (= closes 1) "closed on timeout")]
        [(HttpConnectOk stream)
          (connector.close-connected-stream stream)
          (io.panic "expected connect timeout")]))))

(define (test-cancel-clock-and-fallback) : unit
  (let
    [state (dns.open "" "nameserver 192.0.2.1\n" 0)]
    [u (parse-url "http://127.0.0.1:8080/a")]
    ;; Cancel before DNS.
    (reset! (Success))
    (set! canceled? true)
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr err)
        (expect (= err.phase (connector.HttpPhaseDns)) "pre-DNS cancel phase")
        (expect (= err.kind (connector.Canceled)) "canceled kind")
        (expect
          (= err.retry-safety (connector.HttpRetryNotSafe))
          "canceled not retry-safe")
        (expect (= creates 0) "no socket created")]
      [(HttpConnectOk stream)
        (connector.close-connected-stream stream)
        (io.panic "expected cancel before DNS")])
    ;; Cancel after connect rolls back connected stream.
    (reset! (CancelOnConnect))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr err)
        (expect
          (= err.phase (connector.HttpPhaseConnect))
          "post-connect cancel phase")
        (expect (= err.kind (connector.Canceled)) "post-connect cancel kind")
        (expect
          (= err.disposition (connector.HttpDispositionClosed))
          "rolled back")
        (expect (and (= creates 1) (= closes 1)) "stream rolled back cleanly")]
      [(HttpConnectOk stream)
        (connector.close-connected-stream stream)
        (io.panic "expected cancel rollback")])
    ;; Clock failure after DNS.
    (reset! (ClockAfterDns))
    (dns.turn "clk1.test." 1 (Addresses))
    (let
      [u-dns (parse-url "http://clk1.test:80/a")]
      [cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.default-phase-deadlines)
          4
          16
          64
          64)]
      (match (connector.connect-url! (&mut state) (& u-dns) cfg (caps))
        [(HttpConnectErr err)
          (expect
            (= err.phase (connector.HttpPhaseConnect))
            "clock after DNS fails connect phase")
          (expect (= err.kind (connector.ClockUnavailable)) "clock unavailable")
          (expect (= creates 0) "no connect after clock failure")]
        [(HttpConnectOk stream)
          (connector.close-connected-stream stream)
          (io.panic "expected clock failure after DNS")])
      (dns.finish))
    ;; Clock regression after DNS.
    (reset! (ClockBackAfterDns))
    (dns.turn "clk2.test." 1 (Addresses))
    (let
      [state2 (dns.open "" "nameserver 192.0.2.1\n" 0)]
      [u-dns (parse-url "http://clk2.test:80/a")]
      [cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.default-phase-deadlines)
          4
          16
          64
          64)]
      (match (connector.connect-url! (&mut state2) (& u-dns) cfg (caps))
        [(HttpConnectErr err)
          (expect
            (= err.kind (connector.ClockUnavailable))
            "clock regression rejected")
          (expect (= creates 0) "no connect on clock regression")]
        [(HttpConnectOk stream)
          (connector.close-connected-stream stream)
          (io.panic "expected clock regression failure")])
      (dns.finish))
    ;; Clock failure after connect rolls back.
    (reset! (ClockAfterConnect))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr err)
        (expect
          (= err.kind (connector.ClockUnavailable))
          "post-connect clock failure")
        (expect
          (= err.disposition (connector.HttpDispositionClosed))
          "rolled back")
        (expect (and (= creates 1) (= closes 1)) "closed on clock rollback")]
      [(HttpConnectOk stream)
        (connector.close-connected-stream stream)
        (io.panic "expected post-connect clock rollback")])
    ;; Address fallback (RefuseFirst -> second address connects).
    (reset! (RefuseFirst))
    (dns.turn "multi.test." 1 (TwoV4Addresses))
    (let
      [state3 (dns.open "" "nameserver 192.0.2.1\n" 0)]
      [u-multi (parse-url "http://multi.test:8080/")]
      [cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.default-phase-deadlines)
          4
          16
          64
          64)]
      (match (connector.connect-url! (&mut state3) (& u-multi) cfg (caps))
        [(HttpConnectOk stream)
          (expect (= creates 2) "tried two addresses")
          (expect (= closes 1) "first refused socket closed before second")
          (connector.close-connected-stream stream)]
        [(HttpConnectErr _) (io.panic "expected fallback to second address")])
      (expect (= closes 2) "both sockets closed")
      (dns.finish))
    ;; All refused -> ConnectRefused + AddressCapReached when capped.
    (reset! (RefuseAll))
    (dns.turn "refused.test." 1 (TwoV4Addresses))
    (let
      [state4 (dns.open "" "nameserver 192.0.2.1\n" 0)]
      [u-ref (parse-url "http://refused.test:8080/")]
      [cfg-cap1
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.default-phase-deadlines)
          1
          16
          64
          64)]
      (match (connector.connect-url! (&mut state4) (& u-ref) cfg-cap1 (caps))
        [(HttpConnectErr err)
          (expect
            (= err.kind (connector.AddressCapReached))
            "address cap reported")
          (expect (and (= creates 1) (= closes 1)) "capped attempt closed")]
        [(HttpConnectOk stream)
          (connector.close-connected-stream stream)
          (io.panic "expected address cap")])
      (dns.finish)
      ;; Reuse state4's cached refused.test. at monotonic tick=120.
      (reset! (RefuseAll))
      (set! tick 120)
      (let
        [cfg-all
          (connector.HttpConnectorConfig
            (connector.HttpPlainTcp)
            (policy.OnlyV4)
            (connector.default-phase-deadlines)
            4
            16
            64
            64)]
        (match (connector.connect-url! (&mut state4) (& u-ref) cfg-all (caps))
          [(HttpConnectErr err)
            (expect
              (= err.kind (connector.ConnectRefused))
              "refused mapped cleanly")
            (expect
              (and (= creates 2) (= closes 2))
              "both refused sockets closed")]
          [(HttpConnectOk stream)
            (connector.close-connected-stream stream)
            (io.panic "expected connect refused")])))))

(defstruct BodyOutput
  (:cleanup drop-body-output)
  (text String)
  (disposition exchange.HttpExchangeDisposition (:owned)))

(define (drive-head-step [step : exchange.HttpExchangeHeadStep]) : exchange.HttpExchangeBody
  (match step
    [(HttpExchangeHeadPending _ next)
      (drive-head-step
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue)))]
    [(HttpExchangeInformational _ next)
      (drive-head-step
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue)))]
    [(HttpExchangeResponse resp) resp]
    [(HttpExchangeHeadFailed _) (io.panic "unexpected head failure")]))

(define (drive-head-to-response [pending : exchange.HttpExchangePending]) : exchange.HttpExchangeBody
  (drive-head-step
    (exchange.HttpExchangeHeadPending (exchange.HttpExchangeAdvance) pending)))

(define (drive-body-step
  [step : exchange.HttpExchangeBodyStep]
  [acc : byte_buf.ByteBuf]
  [chunk : byte_buf.ByteBuf]) : BodyOutput
  (match step
    [(HttpExchangeBodyPending _ next)
      (let
        [next-step
          (exchange.exchange-body-step
            next
            (exchange.HttpExchangeContinue)
            (byte_buf.as-mut-bytes (&mut chunk)))]
        (drive-body-step next-step acc chunk))]
    [(HttpExchangeBodyData n next)
      (for [i (iterator.range 0 n)]
        (set! acc (byte_buf.push acc (byte_buf.ref (& chunk) i))))
      (let
        [next-step
          (exchange.exchange-body-step
            next
            (exchange.HttpExchangeContinue)
            (byte_buf.as-mut-bytes (&mut chunk)))]
        (drive-body-step next-step acc chunk))]
    [(HttpExchangeBodyComplete _ _ _ disp)
      (BodyOutput (byte_buf.to-string acc) disp)]
    [(HttpExchangeBodyFailed _) (io.panic "unexpected body failure")]))

(define (read-body-string [resp : exchange.HttpExchangeBody]) : BodyOutput
  (drive-body-step
    (exchange.HttpExchangeBodyPending (exchange.HttpExchangeAdvance) resp)
    (byte_buf.new)
    (byte_buf.from-array (__tl_make-array u8 64))))

(define (drive-upload-early
  [step : exchange.HttpExchangeHeadStep]
  [payload : (& str)]
  [saw-duplex : bool]) : unit
  (match step
    [(HttpExchangeHeadPending interest next)
      (let
        [next-duplex (or saw-duplex (= interest (exchange.HttpExchangeDuplex)))]
        [counts (exchange.exchange-head-counts (& next))]
        [next-step
          (if (< counts.request-payload-consumed 5)
            (exchange.exchange-upload-step
              next
              (exchange.HttpExchangeContinue)
              (exchange.HttpExchangeUploadPush (byte_buf.str-as-bytes payload)))
            (exchange.exchange-upload-step
              next
              (exchange.HttpExchangeContinue)
              (exchange.HttpExchangeUploadPoll)))]
        (drive-upload-early next-step payload next-duplex))]
    [(HttpExchangeInformational _ next)
      (drive-upload-early
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue))
        payload
        saw-duplex)]
    [(HttpExchangeResponse resp)
      (expect
        (= (exchange.exchange-response-head (& resp)).status.code 413)
        "early 413 observed")
      (expect saw-duplex "blocked upload yielded HttpExchangeDuplex")
      (expect (> upload-writes-blocked 0) "blocked upload write occurred")
      (let
        [res (read-body-string resp)]
        (expect (string.eq res.text "stop") "early 413 body")
        (match res.disposition
          [(HttpExchangeClosed) unit]
          [(HttpExchangeReusable c)
            (exchange.exchange-close c)
            (io.panic "early-response upload must close connection")]))]
    [(HttpExchangeHeadFailed _) (io.panic "upload early response failed")]))

(define (drive-upload-backpressure
  [step : exchange.HttpExchangeHeadStep]
  [payload : (& str)]
  [duplex-yields : i64]
  [min-duplex : i64]) : unit
  (match step
    [(HttpExchangeHeadPending interest next)
      (let
        [next-duplex
          (if (= interest (exchange.HttpExchangeDuplex))
            (+ duplex-yields 1)
            duplex-yields)]
        [counts (exchange.exchange-head-counts (& next))]
        [next-step
          (cond
            [(< counts.request-payload-consumed 5)
              (exchange.exchange-upload-step
                next
                (exchange.HttpExchangeContinue)
                (exchange.HttpExchangeUploadPush
                  (byte_buf.str-as-bytes payload)))]
            [(not (exchange.exchange-upload-finish-accepted? (& next)))
              (let
                [trailers (http.headers-empty)]
                (exchange.exchange-upload-step
                  next
                  (exchange.HttpExchangeContinue)
                  (exchange.HttpExchangeUploadFinish (& trailers))))]
            [else
              (when
                (= (string.string-length rx-payload) 0)
                (set!
                  rx-payload
                  "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                (set! rx-offset 0))
              (exchange.exchange-upload-step
                next
                (exchange.HttpExchangeContinue)
                (exchange.HttpExchangeUploadPoll))])]
        (drive-upload-backpressure next-step payload next-duplex min-duplex))]
    [(HttpExchangeInformational _ next)
      (drive-upload-backpressure
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue))
        payload
        duplex-yields
        min-duplex)]
    [(HttpExchangeResponse resp)
      (expect
        (= (exchange.exchange-response-head (& resp)).status.code 200)
        "backpressure upload completed with 200")
      (expect
        (>= duplex-yields min-duplex)
        "backpressure upload yielded HttpExchangeDuplex")
      (let
        [res (read-body-string resp)]
        (expect (string.eq res.text "ok") "backpressure response body")
        (match res.disposition
          [(HttpExchangeReusable c) (exchange.exchange-close c)]
          [(HttpExchangeClosed)
            (io.panic "completed backpressure upload should be reusable")]))]
    [(HttpExchangeHeadFailed _)
      (io.panic "upload under backpressure must not fail")]))

(define (run-upload-backpressure-case
  [state : (&mut resolver.Resolver)]
  [u : (& url.HttpUrl)]
  [io-work : i64]
  [blocks : i64]
  [min-duplex : i64]) : unit
  (reset! (HttpUploadBackpressure))
  (set! backpressure-blocks-remaining blocks)
  (match (connector.connect-url!
    state
    u
    (connector.default-connector-config)
    (caps))
    [(HttpConnectErr _) (io.panic "connect for backpressure upload failed")]
    [(HttpConnectOk stream)
      (let
        [conn (connector.connected-stream-into-connection stream)]
        (exchange.exchange-connection-set-limits!
          (&mut conn)
          (net.NetLimits (net.Deadline 100000) canceled io-work))
        (match (exchange.exchange-start-upload
          conn
          (http.HttpMethod (byte_buf.from-string "POST"))
          (http.HttpRequestTarget (byte_buf.from-string "/backpressure"))
          (host-headers "127.0.0.1:8080")
          (exchange.default-exchange-limits)
          (trailer_policy.trailer-policy-empty)
          (http.HttpRequestBodyFixed 5)
          (encode.default-request-body-limits))
          [(HttpExchangeRejected _ c)
            (exchange.exchange-close c)
            (io.panic "backpressure upload rejected")]
          [(HttpExchangeStarted pending)
            (let
              [payload : String "abcde"]
              (drive-upload-backpressure
                (exchange.HttpExchangeHeadPending
                  (exchange.HttpExchangeAdvance)
                  pending)
                (& payload)
                0
                min-duplex))]))])
  (expect (= upload-writes-blocked blocks) "all backpressure writes observed")
  (expect (= closes 1) "backpressure upload socket closed cleanly"))

(define (test-exchange-tcp-seam) : unit
  (let
    [state (dns.open "" "nameserver 192.0.2.1\n" 0)]
    [u (parse-url "http://127.0.0.1:8080/hello")]
    ;; 1. Full GET over HttpExchangeTcpStream + idle probe Ready/Closed/UnexpectedData.
    (reset! (HttpGetOk))
    (set! rx-payload "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for GET failed")]
      [(HttpConnectOk stream)
        (let
          [conn (connector.connected-stream-into-connection stream)]
          (match (exchange.exchange-start
            conn
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/hello"))
            (host-headers "127.0.0.1:8080")
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "GET rejected")]
            [(HttpExchangeStarted pending)
              (let
                [resp (drive-head-to-response pending)]
                [done (read-body-string resp)]
                (expect (string.eq done.text "hello") "GET response body")
                (match done.disposition
                  [(HttpExchangeClosed)
                    (io.panic "expected reusable keep-alive connection")]
                  [(HttpExchangeReusable idle)
                    (set! scenario (HttpIdleReady))
                    (match (exchange.exchange-connection-probe-idle! idle)
                      [(HttpExchangeIdleReady live-conn)
                        (expect (= closes 0) "ready probe keeps socket open")
                        (set! scenario (HttpIdleClosed))
                        (match (exchange.exchange-connection-probe-idle!
                          live-conn)
                          [(HttpExchangeIdleClosed)
                            (expect (= closes 1) "closed probe closes socket")]
                          [(HttpExchangeIdleReady c)
                            (exchange.exchange-close c)
                            (io.panic "expected idle closed")]
                          [(HttpExchangeIdleUnexpectedData)
                            (io.panic "expected idle closed")])]
                      [(HttpExchangeIdleClosed)
                        (io.panic "expected idle ready")]
                      [(HttpExchangeIdleUnexpectedData)
                        (io.panic "expected idle ready")])]))]))])
    ;; Unexpected data on idle probe.
    (reset! (HttpIdleUnexpectedData))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for unexpected data failed")]
      [(HttpConnectOk stream)
        (match (exchange.exchange-connection-probe-idle!
          (connector.connected-stream-into-connection stream))
          [(HttpExchangeIdleUnexpectedData)
            (expect (= closes 1) "unexpected data probe closes socket")]
          [(HttpExchangeIdleReady c)
            (exchange.exchange-close c)
            (io.panic "expected unexpected data")]
          [(HttpExchangeIdleClosed) (io.panic "expected unexpected data")])])
    ;; 2. Upload with blocked write + early 413 response (non-deadlocking duplex write + try-read! probe).
    (reset! (HttpUploadEarlyResponse))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for upload failed")]
      [(HttpConnectOk stream)
        (let
          [conn (connector.connected-stream-into-connection stream)]
          (match (exchange.exchange-start-upload
            conn
            (http.HttpMethod (byte_buf.from-string "POST"))
            (http.HttpRequestTarget (byte_buf.from-string "/upload"))
            (host-headers "127.0.0.1:8080")
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty)
            (http.HttpRequestBodyFixed 5)
            (encode.default-request-body-limits))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "upload rejected")]
            [(HttpExchangeStarted pending)
              (let
                [payload : String "abcde"]
                (drive-upload-early
                  (exchange.HttpExchangeHeadPending
                    (exchange.HttpExchangeAdvance)
                    pending)
                  (& payload)
                  false))]))])
    (expect (= closes 1) "upload socket closed cleanly")
    ;; 2b. Low io-work=2 and sustained backpressure (>10 blocked writes) both
    ;; yield HttpExchangeDuplex without exhausting or mutating adapter.limits.work.
    (run-upload-backpressure-case (&mut state) (& u) 2 12 12)
    (run-upload-backpressure-case (&mut state) (& u) 16 14 7)
    ;; 2c. Upload probe (HttpExchangeUploadPoll) after limits.deadline expires
    ;; times out instead of returning HttpExchangeWouldBlock.
    (reset! (HttpUploadBackpressure))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for upload poll timeout failed")]
      [(HttpConnectOk stream)
        (let
          [origin (url.http-url-origin (& u))]
          [conn (connector.connected-stream-into-connection stream)]
          (exchange.exchange-connection-set-limits!
            (&mut conn)
            (net.NetLimits (net.Deadline 150) canceled 16))
          (match (exchange.exchange-start-upload
            conn
            (http.HttpMethod (byte_buf.from-string "POST"))
            (http.HttpRequestTarget
              (byte_buf.from-string "/upload-poll-timeout"))
            (host-headers "127.0.0.1:8080")
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty)
            (http.HttpRequestBodyFixed 5)
            (encode.default-request-body-limits))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "upload poll timeout rejected")]
            [(HttpExchangeStarted pending)
              (match (exchange.exchange-head-step
                pending
                (exchange.HttpExchangeContinue))
                [(HttpExchangeHeadPending _ next)
                  (set! tick 150)
                  (match (exchange.exchange-upload-step
                    next
                    (exchange.HttpExchangeContinue)
                    (exchange.HttpExchangeUploadPoll))
                    [(HttpExchangeHeadFailed err)
                      (expect
                        (= err.phase (exchange.HttpExchangeResponseHead))
                        "expired upload poll fails in response head")
                      (match (& err.cause)
                        [(HttpExchangeTransport (HttpBodyTimeout)) unit]
                        [_
                          (io.panic
                            "expected HttpBodyTimeout on expired upload poll")])
                      (let
                        [terr
                          (connector.transport-error-from-exchange
                            (& origin)
                            (& err))]
                        (expect
                          (= terr.phase (connector.HttpPhaseResponseHeader))
                          "upload poll timeout phase")
                        (expect
                          (= terr.kind (connector.TimedOut))
                          "upload poll timeout kind")
                        (expect
                          (= terr.retry-safety (connector.HttpRetryUnknown))
                          "upload poll timeout retry safety"))]
                    [(HttpExchangeHeadPending _ p)
                      (exchange.exchange-abandon-head p)
                      (io.panic "expired upload poll must time out, not block")]
                    [(HttpExchangeInformational _ p)
                      (exchange.exchange-abandon-head p)
                      (io.panic "expected upload poll timeout")]
                    [(HttpExchangeResponse b)
                      (exchange.exchange-abandon-body b)
                      (io.panic "expected upload poll timeout")])]
                [(HttpExchangeInformational _ p)
                  (exchange.exchange-abandon-head p)
                  (io.panic "expected upload request head send")]
                [(HttpExchangeResponse b)
                  (exchange.exchange-abandon-body b)
                  (io.panic "expected upload request head send")]
                [(HttpExchangeHeadFailed _)
                  (io.panic "expected upload request head send")])]))])
    (expect (= closes 1) "expired upload poll closed socket")
    ;; 3. Phase deadline switching with exchange-pending-set-limits! and exchange-body-set-limits!.
    (reset! (HttpReadTimeout))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for read timeout failed")]
      [(HttpConnectOk stream)
        (let
          [origin (url.http-url-origin (& u))]
          [conn (connector.connected-stream-into-connection stream)]
          (match (exchange.exchange-start
            conn
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/slow"))
            (host-headers "127.0.0.1:8080")
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "slow GET rejected")]
            [(HttpExchangeStarted pending)
              ;; Step 1 sends request head under initial write limits (succeeds).
              (match (exchange.exchange-head-step
                pending
                (exchange.HttpExchangeContinue))
                [(HttpExchangeHeadPending _ next)
                  ;; Switch to tight response-header deadline (tick=100, deadline=120).
                  (exchange.exchange-pending-set-limits!
                    (&mut next)
                    (net.NetLimits (net.Deadline 120) canceled 64))
                  (match (exchange.exchange-head-step
                    next
                    (exchange.HttpExchangeContinue))
                    [(HttpExchangeHeadFailed err)
                      (expect
                        (= err.phase (exchange.HttpExchangeResponseHead))
                        "timed out in response head")
                      (expect
                        (= last-read-deadline 120)
                        "response header phase deadline applied")
                      (let
                        [terr
                          (connector.transport-error-from-exchange
                            (& origin)
                            (& err))]
                        (expect
                          (= terr.phase (connector.HttpPhaseResponseHeader))
                          "mapped response header phase")
                        (expect
                          (= terr.kind (connector.TimedOut))
                          "mapped timeout")
                        (expect
                          (string.eq terr.origin "http://127.0.0.1:8080")
                          "canonical origin only")
                        (expect
                          (= terr.retry-safety (connector.HttpRetryUnknown))
                          "request head bytes were sent"))]
                    [(HttpExchangeHeadPending _ p)
                      (exchange.exchange-abandon-head p)
                      (io.panic "expected response head timeout")]
                    [(HttpExchangeInformational _ p)
                      (exchange.exchange-abandon-head p)
                      (io.panic "expected response head timeout")]
                    [(HttpExchangeResponse b)
                      (exchange.exchange-abandon-body b)
                      (io.panic "expected response head timeout")])]
                [(HttpExchangeInformational _ p)
                  (exchange.exchange-abandon-head p)
                  (io.panic "expected request head send to succeed")]
                [(HttpExchangeResponse b)
                  (exchange.exchange-abandon-body b)
                  (io.panic "expected request head send to succeed")]
                [(HttpExchangeHeadFailed _)
                  (io.panic "expected request head send to succeed")])]))])
    (expect (= closes 1) "read timeout closed socket")
    ;; 4. Response-body idle timeout via exchange-body-set-limits! + transport-error classification.
    (reset! (HttpBodyIdleTimeout))
    (set! rx-payload "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for body idle timeout failed")]
      [(HttpConnectOk stream)
        (let
          [origin (url.http-url-origin (& u))]
          [conn (connector.connected-stream-into-connection stream)]
          (match (exchange.exchange-start
            conn
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/partial"))
            (host-headers "127.0.0.1:8080")
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "partial GET rejected")]
            [(HttpExchangeStarted pending)
              (let
                [resp (drive-head-to-response pending)]
                [buf (byte_buf.from-array (__tl_make-array u8 16))]
                (match (exchange.exchange-body-step
                  resp
                  (exchange.HttpExchangeContinue)
                  (byte_buf.as-mut-bytes (&mut buf)))
                  [(HttpExchangeBodyData n next)
                    (expect (= n 3) "read initial 3 bytes")
                    (exchange.exchange-body-set-limits!
                      (&mut next)
                      (net.NetLimits (net.Deadline 135) canceled 64))
                    (match (exchange.exchange-body-step
                      next
                      (exchange.HttpExchangeContinue)
                      (byte_buf.as-mut-bytes (&mut buf)))
                      [(HttpExchangeBodyFailed err)
                        (expect
                          (= err.phase (exchange.HttpExchangeResponseBody))
                          "timed out in body")
                        (expect
                          (= last-read-deadline 135)
                          "body idle deadline applied")
                        (match (& err.cause)
                          [(HttpExchangeBodyError body-err)
                            (match (& body-err.kind)
                              [(HttpBodyIncomplete (HttpBodyTimeout)) unit]
                              [_
                                (io.panic
                                  "expected HttpBodyIncomplete(HttpBodyTimeout)")])]
                          [_ (io.panic "expected HttpExchangeBodyError")])
                        (let
                          [terr
                            (connector.transport-error-from-exchange
                              (& origin)
                              (& err))]
                          (expect
                            (= terr.phase (connector.HttpPhaseResponseBody))
                            "mapped response body timeout phase")
                          (expect
                            (= terr.kind (connector.TimedOut))
                            "mapped response body timeout kind")
                          (expect
                            (string.eq terr.origin "http://127.0.0.1:8080")
                            "mapped response body timeout origin")
                          (expect
                            (= terr.retry-safety (connector.HttpRetryNotSafe))
                            "response body timeout not retry-safe")
                          (expect
                            (=
                              terr.disposition
                              (connector.HttpDispositionClosed))
                            "response body timeout closed disposition"))]
                      [(HttpExchangeBodyPending _ b)
                        (exchange.exchange-abandon-body b)
                        (io.panic "expected body idle timeout")]
                      [(HttpExchangeBodyData _ b)
                        (exchange.exchange-abandon-body b)
                        (io.panic "expected body idle timeout")]
                      [(HttpExchangeBodyComplete _ _ _ d)
                        (exchange.exchange-drop-disposition d)
                        (io.panic "expected body idle timeout")])]
                  [(HttpExchangeBodyPending _ b)
                    (exchange.exchange-abandon-body b)
                    (io.panic "expected initial body bytes")]
                  [(HttpExchangeBodyComplete _ _ _ d)
                    (exchange.exchange-drop-disposition d)
                    (io.panic "expected initial body bytes")]
                  [(HttpExchangeBodyFailed _)
                    (io.panic "expected initial body bytes")]))]))])
    (expect (= closes 1) "body timeout closed socket")
    ;; 4b. Response-body cancellation classification via transport-error-from-exchange.
    (reset! (HttpBodyIdleTimeout))
    (set! rx-payload "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for body cancel failed")]
      [(HttpConnectOk stream)
        (let
          [origin (url.http-url-origin (& u))]
          [conn (connector.connected-stream-into-connection stream)]
          (match (exchange.exchange-start
            conn
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/partial-cancel"))
            (host-headers "127.0.0.1:8080")
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "partial cancel GET rejected")]
            [(HttpExchangeStarted pending)
              (let
                [resp (drive-head-to-response pending)]
                [buf (byte_buf.from-array (__tl_make-array u8 16))]
                (match (exchange.exchange-body-step
                  resp
                  (exchange.HttpExchangeContinue)
                  (byte_buf.as-mut-bytes (&mut buf)))
                  [(HttpExchangeBodyData n next)
                    (expect (= n 3) "read initial 3 bytes before cancel")
                    (set! canceled? true)
                    (match (exchange.exchange-body-step
                      next
                      (exchange.HttpExchangeContinue)
                      (byte_buf.as-mut-bytes (&mut buf)))
                      [(HttpExchangeBodyFailed err)
                        (expect
                          (= err.phase (exchange.HttpExchangeResponseBody))
                          "canceled in body")
                        (match (& err.cause)
                          [(HttpExchangeBodyError body-err)
                            (match (& body-err.kind)
                              [(HttpBodyIncomplete (HttpBodyCancelled)) unit]
                              [_
                                (io.panic
                                  "expected HttpBodyIncomplete(HttpBodyCancelled)")])]
                          [_ (io.panic "expected HttpExchangeBodyError")])
                        (let
                          [terr
                            (connector.transport-error-from-exchange
                              (& origin)
                              (& err))]
                          (expect
                            (= terr.phase (connector.HttpPhaseResponseBody))
                            "mapped response body cancel phase")
                          (expect
                            (= terr.kind (connector.Canceled))
                            "mapped response body cancel kind")
                          (expect
                            (string.eq terr.origin "http://127.0.0.1:8080")
                            "mapped response body cancel origin")
                          (expect
                            (= terr.retry-safety (connector.HttpRetryNotSafe))
                            "response body cancel not retry-safe")
                          (expect
                            (=
                              terr.disposition
                              (connector.HttpDispositionClosed))
                            "response body cancel closed disposition"))]
                      [(HttpExchangeBodyPending _ b)
                        (exchange.exchange-abandon-body b)
                        (io.panic "expected body cancel")]
                      [(HttpExchangeBodyData _ b)
                        (exchange.exchange-abandon-body b)
                        (io.panic "expected body cancel")]
                      [(HttpExchangeBodyComplete _ _ _ d)
                        (exchange.exchange-drop-disposition d)
                        (io.panic "expected body cancel")])]
                  [(HttpExchangeBodyPending _ b)
                    (exchange.exchange-abandon-body b)
                    (io.panic "expected initial body bytes before cancel")]
                  [(HttpExchangeBodyComplete _ _ _ d)
                    (exchange.exchange-drop-disposition d)
                    (io.panic "expected initial body bytes before cancel")]
                  [(HttpExchangeBodyFailed _)
                    (io.panic "expected initial body bytes before cancel")]))]))])
    (expect (= closes 1) "body cancel closed socket")
    ;; 4c. Live upload source cancel classification via transport-error-from-exchange.
    (reset! (HttpUploadBackpressure))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for source cancel failed")]
      [(HttpConnectOk stream)
        (let
          [origin (url.http-url-origin (& u))]
          [conn (connector.connected-stream-into-connection stream)]
          [payload : String "abcde"]
          (match (source.body-bytes
            (byte_buf.str-as-bytes (& payload))
            (source.default-source-limits)
            (http.HttpHeaderPublic))
            [(HttpBodySourceReady attempt)
              (match (exchange.exchange-start-source
                conn
                (http.HttpMethod (byte_buf.from-string "POST"))
                (http.HttpRequestTarget (byte_buf.from-string "/source-cancel"))
                (host-headers "127.0.0.1:8080")
                (exchange.default-exchange-limits)
                (trailer_policy.trailer-policy-empty)
                (http.HttpRequestBodyFixed 5)
                (encode.default-request-body-limits)
                attempt)
                [(HttpExchangeSourceRejected _ _ c)
                  (exchange.exchange-close c)
                  (io.panic "source cancel upload rejected")]
                [(HttpExchangeSourceStarted pending)
                  (match (exchange.exchange-source-step
                    pending
                    (exchange.HttpExchangeContinue))
                    [(HttpExchangeSourcePendingStep _ probed)
                      (match (exchange.exchange-source-step
                        probed
                        (exchange.HttpExchangeContinue))
                        [(HttpExchangeSourcePendingStep _ next)
                          (match (exchange.exchange-source-step-with-cancellation
                            next
                            (exchange.HttpExchangeContinue)
                            (source.body-cancellation true))
                            [(HttpExchangeSourceFailed err _)
                              (expect
                                (= err.phase (exchange.HttpExchangeRequestBody))
                                "live source cancel phase")
                              (match (& err.cause)
                                [(HttpExchangeSourceError (HttpBodyCanceled))
                                  unit]
                                [_
                                  (io.panic
                                    "expected HttpExchangeSourceError(HttpBodyCanceled)")])
                              (let
                                [terr
                                  (connector.transport-error-from-exchange
                                    (& origin)
                                    (& err))]
                                (expect
                                  (=
                                    terr.phase
                                    (connector.HttpPhaseRequestWrite))
                                  "mapped source cancel phase")
                                (expect
                                  (= terr.kind (connector.Canceled))
                                  "mapped source cancel kind")
                                (expect
                                  (string.eq
                                    terr.origin
                                    "http://127.0.0.1:8080")
                                  "mapped source cancel origin")
                                (expect
                                  (=
                                    terr.retry-safety
                                    (connector.HttpRetryNotSafe))
                                  "source cancel not retry-safe")
                                (expect
                                  (=
                                    terr.disposition
                                    (connector.HttpDispositionClosed))
                                  "source cancel closed disposition"))]
                            [(HttpExchangeSourcePendingStep _ p)
                              (exchange.exchange-abandon-source p)
                              (io.panic "expected live source cancel")]
                            [(HttpExchangeSourceInformational _ p)
                              (exchange.exchange-abandon-source p)
                              (io.panic "expected live source cancel")]
                            [(HttpExchangeSourceResponse b _)
                              (exchange.exchange-abandon-body b)
                              (io.panic "expected live source cancel")])]
                        [(HttpExchangeSourceInformational _ p)
                          (exchange.exchange-abandon-source p)
                          (io.panic
                            "expected upload probe before source cancel")]
                        [(HttpExchangeSourceResponse b _)
                          (exchange.exchange-abandon-body b)
                          (io.panic
                            "expected upload probe before source cancel")]
                        [(HttpExchangeSourceFailed _ _)
                          (io.panic
                            "expected upload probe before source cancel")])]
                    [(HttpExchangeSourceInformational _ p)
                      (exchange.exchange-abandon-source p)
                      (io.panic
                        "expected request head send before source cancel")]
                    [(HttpExchangeSourceResponse b _)
                      (exchange.exchange-abandon-body b)
                      (io.panic
                        "expected request head send before source cancel")]
                    [(HttpExchangeSourceFailed _ _)
                      (io.panic
                        "expected request head send before source cancel")])])]
            [(HttpBodySourceRejected _ _)
              (exchange.exchange-close conn)
              (io.panic "source body-bytes failed")]))])
    (expect (= closes 1) "source cancel closed socket")
    ;; 5. Zero-progress write rejected by net.tl + strict mapper.
    (reset! (HttpZeroProgressWrite))
    (match (connector.connect-url!
      (&mut state)
      (& u)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr _) (io.panic "connect for zero progress failed")]
      [(HttpConnectOk stream)
        (let
          [conn (connector.connected-stream-into-connection stream)]
          (match (exchange.exchange-start
            conn
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/z"))
            (host-headers "127.0.0.1:8080")
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "z GET rejected")]
            [(HttpExchangeStarted pending)
              (match (exchange.exchange-head-step
                pending
                (exchange.HttpExchangeContinue))
                [(HttpExchangeHeadFailed err)
                  (expect
                    (= err.phase (exchange.HttpExchangeRequestHead))
                    "zero-progress write failed head")
                  (match (& err.cause)
                    [(HttpExchangeTransport (HttpBodyIoFailure)) unit]
                    [_ (io.panic "expected HttpBodyIoFailure on zero progress")])]
                [(HttpExchangeHeadPending _ p)
                  (exchange.exchange-abandon-head p)
                  (io.panic "expected zero progress write failure")]
                [(HttpExchangeInformational _ p)
                  (exchange.exchange-abandon-head p)
                  (io.panic "expected zero progress write failure")]
                [(HttpExchangeResponse b)
                  (exchange.exchange-abandon-body b)
                  (io.panic "expected zero progress write failure")])]))])
    (expect (= closes 1) "zero progress closed socket")))

(define (test-strict-net-io-mapping) : unit
  ;; Valid progress.
  (match (exchange.exchange-map-net-io
    (net.NetIoResult 4 false false (net.Ok) (net.NoPeer))
    8
    true)
    [(HttpExchangeProgress n) (expect (= n 4) "valid read progress")]
    [_ (io.panic "expected progress")])
  ;; Zero progress (non-EOF) rejected on read and write.
  (match (exchange.exchange-map-net-io
    (net.NetIoResult 0 false false (net.Ok) (net.NoPeer))
    8
    true)
    [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
    [_ (io.panic "zero read progress must fail")])
  (match (exchange.exchange-map-net-io
    (net.NetIoResult 0 false false (net.Ok) (net.NoPeer))
    8
    false)
    [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
    [_ (io.panic "zero write progress must fail")])
  ;; Negative and out-of-range counts rejected.
  (match (exchange.exchange-map-net-io
    (net.NetIoResult -1 false false (net.Ok) (net.NoPeer))
    8
    true)
    [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
    [_ (io.panic "negative progress must fail")])
  (match (exchange.exchange-map-net-io
    (net.NetIoResult 9 false false (net.Ok) (net.NoPeer))
    8
    false)
    [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
    [_ (io.panic "out-of-range progress must fail")])
  ;; Orderly EOF only valid on read with count == 0.
  (match (exchange.exchange-map-net-io
    (net.NetIoResult 0 false true (net.Ok) (net.NoPeer))
    8
    true)
    [(HttpExchangeTerminal (HttpBodyOrderlyEof)) unit]
    [_ (io.panic "orderly EOF on read")])
  (match (exchange.exchange-map-net-io
    (net.NetIoResult 0 false true (net.Ok) (net.NoPeer))
    8
    false)
    [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
    [_ (io.panic "EOF on write must fail")])
  (match (exchange.exchange-map-net-io
    (net.NetIoResult 2 false true (net.Ok) (net.NoPeer))
    8
    true)
    [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
    [_ (io.panic "EOF with nonzero count must fail")])
  (match (exchange.exchange-map-net-io
    (net.NetIoResult 2 true false (net.Ok) (net.NoPeer))
    8
    true)
    [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
    [_ (io.panic "truncated stream read must fail")])
  ;; Error mappings.
  (match (exchange.exchange-map-net-io
    (net.io-error (net.error (net.WouldBlock)))
    8
    true)
    [(HttpExchangeWouldBlock) unit]
    [_ (io.panic "WouldBlock mapping")])
  (match (exchange.exchange-map-net-io
    (net.io-error (net.error (net.TimedOut)))
    8
    true)
    [(HttpExchangeTerminal (HttpBodyTimeout)) unit]
    [_ (io.panic "TimedOut mapping")])
  (match (exchange.exchange-map-net-io
    (net.io-error (net.error (net.Canceled)))
    8
    true)
    [(HttpExchangeTerminal (HttpBodyCancelled)) unit]
    [_ (io.panic "Canceled mapping")])
  (match (exchange.exchange-map-net-io
    (net.io-error (net.error (net.ConnectionReset)))
    8
    true)
    [(HttpExchangeTerminal (HttpBodyReset)) unit]
    [_ (io.panic "ConnectionReset mapping")]))

(define (test-approved-plan-helpers) : unit
  (let
    [state (dns.open "" "nameserver 192.0.2.1\n" 0)]
    [u1 (parse-url "http://127.0.0.1:8080/start")]
    [headers (host-headers "127.0.0.1:8080")]
    [prov
      (array
        (redirect.HttpRedirectProvenance
          (redirect.HttpRedirectCaller)
          false
          false))]
    [req
      (match (redirect.redirect-request
        u1
        (http.HttpMethod (byte_buf.from-string "GET"))
        (http.HttpRequestPlanNone)
        headers
        (& prov))
        [(HttpRedirectRequestOk r) r]
        [_ (io.panic "redirect request")])]
    [resp-wire : String
      "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:8081/next?x=1\r\nContent-Length: 0\r\n\r\n"]
    [parser
      (match (head.response-parser-new
        (http.default-head-limits)
        (http.HttpResponseToOther)
        (http.HttpConnectDenied))
        [(HttpResponseParserNewOk p) p]
        [_ (io.panic "response parser")])]
    [resp-head
      (match (head.response-parser-feed
        parser
        (byte_buf.str-as-bytes (& resp-wire)))
        [(HttpResponseFeedComplete h _) h]
        [_ (io.panic "parse 302")])]
    [hist (redirect.redirect-history-empty)]
    [rpolicy (redirect.default-redirect-policy)]
    [plan
      (match (redirect.plan-redirect (& req) (& resp-head) (& rpolicy) (& hist))
        [(HttpRedirectFreshExchange p) p]
        [_ (io.panic "plan redirect")])]
    [pol (connector.HttpPlainTcp)]
    (expect
      (connector.redirect-plan-origin-valid? (& plan))
      "fresh redirect plan approved")
    (reset! (Success))
    (match (connector.connect-redirect-plan!
      (&mut state)
      (& plan)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectOk stream)
        (expect
          (connector.connected-stream-matches-redirect?
            (& stream)
            (& plan)
            (& pol))
          "stream matches approved redirect plan")
        (expect
          (=
            (net.socket-addr-port (connector.connected-stream-peer (& stream)))
            8081)
          "connected to redirect port 8081")
        (connector.close-connected-stream stream)]
      [(HttpConnectErr _) (io.panic "approved redirect connect failed")])
    (expect (= closes 1) "redirect stream closed")
    ;; Tamper plan.origin -> fail closed with UnapprovedTarget and zero I/O.
    (set! plan.origin.port 9999)
    (expect
      (not (connector.redirect-plan-origin-valid? (& plan)))
      "tampered plan rejected")
    (reset! (Success))
    (match (connector.connect-redirect-plan!
      (&mut state)
      (& plan)
      (connector.default-connector-config)
      (caps))
      [(HttpConnectErr err)
        (expect
          (= err.phase (connector.HttpPhasePolicy))
          "tampered redirect policy phase")
        (expect
          (= err.kind (connector.UnapprovedTarget))
          "tampered redirect UnapprovedTarget")
        (expect
          (and (= dns-creates 0) (= creates 0))
          "zero I/O on tampered redirect")]
      [(HttpConnectOk stream)
        (connector.close-connected-stream stream)
        (io.panic "tampered redirect must fail closed")])
    ;; #7339 origin-auth target helpers + prepared destination match.
    (let
      [u-auth (parse-url "http://127.0.0.1:8082/api/items?a=1")]
      [origin (url.http-url-origin (& u-auth))]
      [good-target : String "/api/items?a=1"]
      [bad-frag : String "/api/items#secret"]
      [bad-abs : String "http://127.0.0.1:8082/api/items"]
      [bad-crlf : String "/api\r\nX-Inject: 1"]
      [prepared
        (match (exchange.prepare-url-bodyless
          (http.HttpMethod (byte_buf.from-string "GET"))
          (& u-auth)
          (host-headers "127.0.0.1:8082")
          (exchange.default-exchange-limits)
          (trailer_policy.trailer-policy-empty))
          [(HttpPrepared p) p]
          [_ (io.panic "prepare auth url")])]
      (reset! (Success))
      (match (connector.connect-auth-target!
        (&mut state)
        (& origin)
        (byte_buf.str-as-bytes (& good-target))
        (connector.default-connector-config)
        (caps))
        [(HttpConnectOk stream)
          (expect
            (connector.connected-stream-matches-auth-target?
              (& stream)
              (& origin)
              (byte_buf.str-as-bytes (& good-target))
              (& pol))
            "stream matches auth target")
          (expect
            (connector.connected-stream-matches-prepared?
              (& stream)
              (& prepared)
              (byte_buf.str-as-bytes (& good-target)))
            "stream destination matches prepared exchange")
          (expect
            (not
              (connector.connected-stream-matches-prepared?
                (& stream)
                (& prepared)
                (byte_buf.str-as-bytes (& bad-frag))))
            "fragment target rejected")
          (connector.close-connected-stream stream)]
        [(HttpConnectErr _) (io.panic "valid auth target connect failed")])
      (reset! (Success))
      (match (connector.connect-auth-target!
        (&mut state)
        (& origin)
        (byte_buf.str-as-bytes (& bad-abs))
        (connector.default-connector-config)
        (caps))
        [(HttpConnectErr err)
          (expect
            (= err.kind (connector.UnapprovedTarget))
            "absolute-form rejected")
          (expect (= creates 0) "zero I/O on bad auth target")]
        [(HttpConnectOk stream)
          (connector.close-connected-stream stream)
          (io.panic "bad auth target must fail closed")])
      (match (connector.connect-auth-target!
        (&mut state)
        (& origin)
        (byte_buf.str-as-bytes (& bad-crlf))
        (connector.default-connector-config)
        (caps))
        [(HttpConnectErr err)
          (expect
            (= err.kind (connector.UnapprovedTarget))
            "CRLF target rejected")
          (expect (= creates 0) "zero I/O on CRLF target")]
        [(HttpConnectOk stream)
          (connector.close-connected-stream stream)
          (io.panic "CRLF auth target must fail closed")]))))

(define (main) : i64
  (test-identity-and-deadlines)
  (test-https-rejected)
  (test-literals-and-deadlines)
  (test-cancel-clock-and-fallback)
  (test-exchange-tcp-seam)
  (test-strict-net-io-mapping)
  (test-approved-plan-helpers)
  42)