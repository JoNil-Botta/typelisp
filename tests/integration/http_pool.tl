;# Fake-clock, fake-NetAdapter, and fake-Resolver conformance tests for
;# stdlib.net.http_pool: keying/isolation, caps & eviction order, PoolExhausted,
;# idle peek-probe eviction, stale-connection retry matrix, reusability gate,
;# distinct phase timeouts & cancellations with secret-free HttpTransportError,
;# #7183/#7339 plans, 407 ProxyUnsupported, https rejection, two-client isolation,
;# and deterministic cleanup counts.
(import net_resolver as dns)
(import stdlib.byte_buf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_head_codec as head)
(import stdlib.net.http_origin_auth as oauth)
(import stdlib.net.http_pool as pool)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_trailer_policy as trailer_policy)
(import stdlib.net.http_types as http)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)
(import stdlib.net.url)
(import stdlib.string)

(define max-tokens : i64
  128)

;; Per-token fake socket state (1-indexed tokens).
(define sock-open : (__tl_dyn-array bool)
  (__tl_make-array bool 128))
(define sock-rx : (__tl_dyn-array String)
  (__tl_make-array String 128))
(define sock-rx-off : (__tl_dyn-array i64)
  (__tl_make-array i64 128))
(define sock-tx-bytes : (__tl_dyn-array i64)
  (__tl_make-array i64 128))

;; peek-mode: 0=WouldBlock(Ready), 1=EOF(Closed), 2=UnexpectedData(1 byte)
(define sock-peek-mode : (__tl_dyn-array i64)
  (__tl_make-array i64 128))

;; write-mode:
;; 0=normal, 1=ConnectionReset(0B), 2=BrokenPipe(0B), 3=Partial5ThenReset,
;; 4=Timeout(Blocked), 5=CancelOnWrite, 6=Early413OnBodyWrite, 7=IoFailure(0B)
(define sock-write-mode : (__tl_dyn-array i64)
  (__tl_make-array i64 128))

;; read-mode:
;; 0=normal(rx then EOF), 1=Timeout(Blocked), 2=CancelOnRead,
;; 3=PartialHeadThenReset, 4=BodyIdleTimeout(rx then Blocked),
;; 5=BodyOverallDrip(advance tick 30ms per chunk), 6=BadFraming,
;; 7=ConnectionReset, 8=ChunkedTrickle(47B head then 20B every 30ms, then Blocked),
;; 9=ChunkedTrickleWithBlocked(47B head then Blocked+20B every 30ms, then Blocked)
(define sock-read-mode : (__tl_dyn-array i64)
  (__tl_make-array i64 128))
(define sock-read-alt : (__tl_dyn-array bool)
  (__tl_make-array bool 128))
(define sock-closed-order : (__tl_dyn-array i64)
  (__tl_make-array i64 128))

;; Global fake clock / adapter counters.
(define tick : i64
  1000)
(define canceled? : bool
  false)
(define next-token : i64
  1)
(define total-creates : i64
  0)
(define total-closes : i64
  0)
(define open-count : i64
  0)
(define closed-order-len : i64
  0)
(define dns-mode : i64
  0)

;; connect-mode: 0=immediate ok, 1=timeout(PendingConnect+Blocked), 2=cancel on connect
(define connect-mode : i64
  0)
(define default-rx : String
  "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
(define next-create-write-mode : i64
  0)
(define next-create-read-mode : i64
  0)
(define last-write-deadline : i64
  -1)
(define last-read-deadline : i64
  -1)

(define (expect [ok? : bool] [message : (& str)]) : unit
  (unless ok? (io.panic message)))

(define (reset-net!) : unit
  (expect (= open-count 0) "fake TCP socket leaked before reset")
  (for [i (iterator.range 0 max-tokens)]
    (set! (array-ref sock-open i) false)
    (set! (array-ref sock-rx i) "")
    (set! (array-ref sock-rx-off i) 0)
    (set! (array-ref sock-tx-bytes i) 0)
    (set! (array-ref sock-peek-mode i) 0)
    (set! (array-ref sock-write-mode i) 0)
    (set! (array-ref sock-read-mode i) 0)
    (set! (array-ref sock-read-alt i) false)
    (set! (array-ref sock-closed-order i) 0))
  (set! tick 1000)
  (set! canceled? false)
  (set! next-token 1)
  (set! total-creates 0)
  (set! total-closes 0)
  (set! open-count 0)
  (set! closed-order-len 0)
  (set! dns-mode 0)
  (set! connect-mode 0)
  (set! default-rx "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
  (set! next-create-write-mode 0)
  (set! next-create-read-mode 0)
  (set! last-write-deadline -1)
  (set! last-read-deadline -1))

(define (now [_ctx : i64]) : i64
  tick)

(define (canceled) : bool
  canceled?)

(define (deadline-ms [d : net.NetDeadline]) : i64
  (match d
    [(NoDeadline) -1]
    [(Deadline ms) ms]))

(define (queue-rx! [tok : i64] [payload : String]) : unit
  (set! (array-ref sock-rx tok) payload)
  (set! (array-ref sock-rx-off tok) 0))

(define (copy-token-rx [tok : i64] [buf : byte_buf.ByteBuf] [max-count : i64]) : (Tuple
    byte_buf.ByteBuf
    i64)
  (let
    [payload : String (string.copy (array-ref sock-rx tok))]
    [off : i64 (array-ref sock-rx-off tok)]
    [total : i64 (string.string-length payload)]
    [avail : i64 (- total off)]
    [n : i64
      (if (< avail max-count)
        avail
        max-count)]
    (for [i (iterator.range 0 n)]
      (set!
        (array-ref buf.slots i)
        (cast (string.string-ref payload (+ off i)) : u8)))
    (set! buf.len n)
    (set! (array-ref sock-rx-off tok) (+ off n))
    (tuple buf n)))

(define (dispatch
  [ctx : i64]
  [req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (when
    (= req.kind (Datagram))
    (when
      (= dns-mode 1)
      (match req.operation
        [(Create) (return (net.NetReply (net.Created 1000) buffer 1))]
        [(LocalAddress)
          (return
            (net.NetReply
              (net.Endpoint
                (net.V4 (net.SocketAddrV4 (ip.ipv4 192 0 2 111) 49153)))
              buffer
              1))]
        [(PeerAddress)
          (return
            (net.NetReply
              (net.Endpoint (net.V4 (net.SocketAddrV4 (ip.ipv4 192 0 2 1) 53)))
              buffer
              1))]
        [(or (Write) (Send) (SendTo))
          (return (net.NetReply (net.Data buffer.len false) buffer 1))]
        [(or (Read) (Receive) (ReceiveFrom))
          (+= tick 25)
          (return
            (net.NetReply (net.Failed (net.error (net.TimedOut))) buffer 1))]
        [(WaitRead)
          (+= tick 25)
          (return (net.NetReply (net.Blocked) buffer 1))]
        [(Close) (return (net.NetReply (net.Complete) buffer 1))]
        [_ (return (net.NetReply (net.Complete) buffer 1))]))
    (when
      (= dns-mode 2)
      (match req.operation
        [(Create)
          (set! canceled? true)
          (return (net.NetReply (net.Created 1000) buffer 1))]
        [(Close) (return (net.NetReply (net.Complete) buffer 1))]
        [_ (return (net.NetReply (net.Blocked) buffer 1))]))
    (return (dns.dispatch ctx req buffer)))
  (match req.operation
    [(Create)
      (let
        [tok : i64 next-token]
        (expect (< tok max-tokens) "fake token table capacity")
        (+= next-token 1)
        (+= total-creates 1)
        (+= open-count 1)
        (set! (array-ref sock-open tok) true)
        (set! (array-ref sock-rx tok) (string.copy default-rx))
        (set! (array-ref sock-rx-off tok) 0)
        (set! (array-ref sock-tx-bytes tok) 0)
        (set! (array-ref sock-peek-mode tok) 0)
        (set! (array-ref sock-write-mode tok) next-create-write-mode)
        (set! (array-ref sock-read-mode tok) next-create-read-mode)
        (set! (array-ref sock-read-alt tok) false)
        (set! next-create-write-mode 0)
        (set! next-create-read-mode 0)
        (when (= connect-mode 2) (set! canceled? true))
        (let
          [step : net.NetStep
            (if (= connect-mode 1)
              (net.PendingConnect tok)
              (net.Created tok))]
          (net.NetReply step buffer 1)))]
    [(FinishConnect)
      (expect (array-ref sock-open req.token) "finish-connect live token")
      (net.NetReply (net.Blocked) buffer 1)]
    [(WaitWrite)
      (+= tick req.value)
      (net.NetReply (net.Blocked) buffer 1)]
    [(WaitRead)
      (+= tick req.value)
      (net.NetReply (net.Blocked) buffer 1)]
    [(Write)
      (let
        [tok : i64 req.token]
        [mode : i64 (array-ref sock-write-mode tok)]
        [tx : i64 (array-ref sock-tx-bytes tok)]
        (expect (array-ref sock-open tok) "write live token")
        (set! last-write-deadline (deadline-ms req.limits.deadline))
        (cond
          [(= mode 1)
            (net.NetReply
              (net.Failed (net.error (net.ConnectionReset)))
              buffer
              1)]
          [(= mode 2)
            (net.NetReply (net.Failed (net.error (net.BrokenPipe))) buffer 1)]
          [(= mode 3)
            (if (= tx 0)
              (let
                [partial : i64
                  (if (< buffer.len 5)
                    buffer.len
                    5)]
                (set! (array-ref sock-tx-bytes tok) partial)
                (net.NetReply (net.Data partial false) buffer 1))
              (net.NetReply
                (net.Failed (net.error (net.ConnectionReset)))
                buffer
                1))]
          [(= mode 4) (net.NetReply (net.Blocked) buffer 1)]
          [(= mode 5)
            (set! canceled? true)
            (net.NetReply (net.Blocked) buffer 1)]
          [(and (= mode 6) (> tx 0))
            (queue-rx!
              tok
              "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 4\r\n\r\nstop")
            (set! (array-ref sock-read-mode tok) 0)
            (net.NetReply (net.Blocked) buffer 1)]
          [(= mode 7)
            (net.NetReply (net.Failed (net.error (net.PeerClosed))) buffer 1)]
          [else
            (set! (array-ref sock-tx-bytes tok) (+ tx buffer.len))
            (when
              (and
                (>=
                  (array-ref sock-rx-off tok)
                  (string.string-length (array-ref sock-rx tok)))
                (> (string.string-length default-rx) 0))
              (queue-rx! tok (string.copy default-rx)))
            (net.NetReply (net.Data buffer.len false) buffer 1)]))]
    [(Read)
      (let
        [tok : i64 req.token]
        [mode : i64 (array-ref sock-read-mode tok)]
        [wmode : i64 (array-ref sock-write-mode tok)]
        [off : i64 (array-ref sock-rx-off tok)]
        [total : i64 (string.string-length (array-ref sock-rx tok))]
        (expect (array-ref sock-open tok) "read live token")
        (set! last-read-deadline (deadline-ms req.limits.deadline))
        (cond
          [(= mode 1) (net.NetReply (net.Blocked) buffer 1)]
          [(= mode 2)
            (set! canceled? true)
            (net.NetReply (net.Blocked) buffer 1)]
          [(= mode 3)
            (if (= off 0)
              (let
                [copied (copy-token-rx tok buffer 8)]
                (net.NetReply
                  (net.Data (tuple-ref copied 1) false)
                  (tuple-ref copied 0)
                  1))
              (net.NetReply
                (net.Failed (net.error (net.ConnectionReset)))
                buffer
                1))]
          [(and (= mode 4) (>= off total))
            (net.NetReply (net.Blocked) buffer 1)]
          [(= mode 5)
            (if (< off total)
              (let
                [cap : i64
                  (if (= off 0)
                    38
                    2)]
                [copied (copy-token-rx tok buffer cap)]
                (when (> off 0) (+= tick 20))
                (net.NetReply
                  (net.Data (tuple-ref copied 1) false)
                  (tuple-ref copied 0)
                  1))
              (net.NetReply (net.Blocked) buffer 1))]
          [(= mode 6)
            (let
              [cap (array-length buffer.slots)]
              [copied (copy-token-rx tok buffer cap)]
              (net.NetReply
                (net.Data (tuple-ref copied 1) false)
                (tuple-ref copied 0)
                1))]
          [(= mode 7)
            (net.NetReply
              (net.Failed (net.error (net.ConnectionReset)))
              buffer
              1)]
          [(= mode 8)
            (if (< off total)
              (let
                [cap : i64
                  (if (= off 0)
                    47
                    20)]
                [copied (copy-token-rx tok buffer cap)]
                (when (> off 0) (+= tick 30))
                (net.NetReply
                  (net.Data (tuple-ref copied 1) false)
                  (tuple-ref copied 0)
                  1))
              (net.NetReply (net.Blocked) buffer 1))]
          [(= mode 9)
            (cond
              [(>= off total) (net.NetReply (net.Blocked) buffer 1)]
              [(= off 0)
                (let
                  [copied (copy-token-rx tok buffer 47)]
                  (net.NetReply
                    (net.Data (tuple-ref copied 1) false)
                    (tuple-ref copied 0)
                    1))]
              [(not (array-ref sock-read-alt tok))
                (set! (array-ref sock-read-alt tok) true)
                (+= tick 10)
                (net.NetReply
                  (net.Failed (net.error (net.WouldBlock)))
                  buffer
                  1)]
              [else
                (set! (array-ref sock-read-alt tok) false)
                (let
                  [copied (copy-token-rx tok buffer 20)]
                  (+= tick 20)
                  (net.NetReply
                    (net.Data (tuple-ref copied 1) false)
                    (tuple-ref copied 0)
                    1))])]
          [(and (= wmode 6) (= total 0)) (net.NetReply (net.Blocked) buffer 1)]
          [(< off total)
            (let
              [cap (array-length buffer.slots)]
              [copied (copy-token-rx tok buffer cap)]
              (net.NetReply
                (net.Data (tuple-ref copied 1) false)
                (tuple-ref copied 0)
                1))]
          [else (net.NetReply (net.Data 0 false) buffer 1)]))]
    [(Peek)
      (let
        [tok : i64 req.token]
        [pmode : i64 (array-ref sock-peek-mode tok)]
        (expect (array-ref sock-open tok) "peek live token")
        (cond
          [(= pmode 1) (net.NetReply (net.Data 0 false) buffer 1)]
          [(= pmode 2)
            (set! (array-ref buffer.slots 0) 88)
            (set! buffer.len 1)
            (net.NetReply (net.Data 1 false) buffer 1)]
          [else (net.NetReply (net.Blocked) buffer 1)]))]
    [(Close)
      (let
        [tok : i64 req.token]
        (expect (array-ref sock-open tok) "close live token once")
        (set! (array-ref sock-open tok) false)
        (-= open-count 1)
        (+= total-closes 1)
        (when
          (< closed-order-len max-tokens)
          (set! (array-ref sock-closed-order closed-order-len) tok)
          (+= closed-order-len 1))
        (net.NetReply (net.Complete) buffer 1))]
    [_ (io.panic "unexpected TCP op")]))

(define (caps) : query.Capabilities
  (query.Capabilities (net.NetAdapter 0 now dispatch) dns.entropy canceled))

(define (make-resolver) : resolver.Resolver
  (dns.open
    "127.0.0.1 a.test b.test c.test example.test\n::1 v6.test\n"
    "nameserver 192.0.2.1\n"
    0))

(define (parse-url [text : (& str)]) : url.HttpUrl
  (match (url.parse-http-url text (url.default-url-limits))
    [(HttpUrlOk u) u]
    [(HttpUrlErr _) (io.panic "parse-url failed")]))

(define (make-header [name : String] [value : String]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderValue (byte_buf.from-string value))
    (http.HttpHeaderPublic)))

(define (host-headers [host : String]) : http.HttpHeaders
  (http.headers-append (http.headers-empty) (make-header "host" host)))

(define (make-pool-ok [cfg : pool.HttpPoolConfig]) : pool.HttpPool
  (match (pool.pool-new cfg)
    [(HttpPoolOk p) p]
    [(HttpPoolErr _) (io.panic "expected valid HttpPoolConfig")]))

(define (expect-invalid-config [cfg : pool.HttpPoolConfig] [msg : (& str)]) : unit
  (match (pool.pool-new cfg)
    [(HttpPoolOk p)
      (pool.close-pool p)
      (io.panic msg)]
    [(HttpPoolErr err)
      (expect (= err.phase (connector.HttpPhaseConfig)) "config phase")
      (expect (= err.kind (connector.InvalidConfig)) "InvalidConfig kind")
      (expect
        (= err.disposition (connector.HttpDispositionNotOpened))
        "not opened")]))

;; 1. Config validation
(define (test-config-validation) : unit
  (reset-net!)
  (let
    [base (pool.default-pool-config)]
    (expect-invalid-config
      (pool.HttpPoolConfig 0 1 0 0 1000 1000 1 base.connector base.exchange)
      "max-total=0")
    (expect-invalid-config
      (pool.HttpPoolConfig 4 0 2 0 1000 1000 1 base.connector base.exchange)
      "max-per-origin=0")
    (expect-invalid-config
      (pool.HttpPoolConfig 2 3 2 2 1000 1000 1 base.connector base.exchange)
      "per-origin > total")
    (expect-invalid-config
      (pool.HttpPoolConfig 4 2 -1 0 1000 1000 1 base.connector base.exchange)
      "negative max-idle-total")
    (expect-invalid-config
      (pool.HttpPoolConfig 4 2 5 2 1000 1000 1 base.connector base.exchange)
      "max-idle-total > max-total")
    (expect-invalid-config
      (pool.HttpPoolConfig 4 2 2 3 1000 1000 1 base.connector base.exchange)
      "max-idle-per-origin > max-idle-total")
    (expect-invalid-config
      (pool.HttpPoolConfig 4 2 2 2 0 1000 1 base.connector base.exchange)
      "max-idle-age-ms=0 with idle>0")
    (expect-invalid-config
      (pool.HttpPoolConfig 4 2 2 2 1000 0 1 base.connector base.exchange)
      "max-lifetime-ms=0")
    (expect-invalid-config
      (pool.HttpPoolConfig 4 2 2 2 1000 1000 0 base.connector base.exchange)
      "max-requests=0")
    ;; max-idle-total=0 with max-idle-age-ms=0 IS valid (idle pooling disabled).
    (let
      [no-idle
        (make-pool-ok
          (pool.HttpPoolConfig 4 2 0 0 0 1000 1 base.connector base.exchange))]
      [s (pool.pool-close! no-idle)]
      (expect (= s.closes 0) "no-idle close count")))
  (expect (= total-creates 0) "config validation opens 0 sockets"))

(define (checkout-and-return-in-active-arena!
  [p : (&mut pool.HttpPool)]
  [state : (&mut resolver.Resolver)]) : unit
  (let
    [u-a1 (parse-url "http://EXAMPLE.TEST:80/one")]
    [o-a1 (url.http-url-origin (& u-a1))]
    (match (pool.pool-checkout-origin! p state (& o-a1) (caps))
      [(HttpPoolLeased lease)
        (expect (not (pool.lease-reused? (& lease))) "first dial not reused")
        (expect (pool.pool-return! p lease tick) "returned in scratch")]
      [(HttpPoolCheckoutErr _) (io.panic "checkout a1 failed")])))

;; 2. Keying, origin + policy isolation, and arena-outliving keys
(define (test-keying-and-isolation) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [p (make-pool-ok (pool.default-pool-config))]
    [u-a1 (parse-url "http://EXAMPLE.TEST:80/one")]
    [u-a2 (parse-url "http://example.test/two")]
    [u-b (parse-url "http://b.test/one")]
    [u-port (parse-url "http://example.test:8080/one")]
    [o-a1 (url.http-url-origin (& u-a1))]
    [o-a2 (url.http-url-origin (& u-a2))]
    [o-b (url.http-url-origin (& u-b))]
    [o-port (url.http-url-origin (& u-port))]
    ;; Checkout & return, then verify canonical origin reuse!
    (checkout-and-return-in-active-arena! (&mut p) (&mut state))
    ;; Now scratch is destroyed; canonical equivalent origin MUST still match & reuse!
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-a2) (caps))
      [(HttpPoolLeased lease)
        (expect
          (pool.lease-reused? (& lease))
          "canonical origin reused after scratch destroy")
        (expect (pool.pool-return! (&mut p) lease tick) "returned a2")]
      [(HttpPoolCheckoutErr _) (io.panic "checkout a2 failed")])
    ;; Different host MUST NOT reuse!
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-b) (caps))
      [(HttpPoolLeased lease)
        (expect (not (pool.lease-reused? (& lease))) "different host isolated")
        (expect (pool.pool-return! (&mut p) lease tick) "returned b")]
      [(HttpPoolCheckoutErr _) (io.panic "checkout b failed")])
    ;; Different port MUST NOT reuse!
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-port) (caps))
      [(HttpPoolLeased lease)
        (expect (not (pool.lease-reused? (& lease))) "different port isolated")
        (expect (pool.pool-return! (&mut p) lease tick) "returned port")]
      [(HttpPoolCheckoutErr _) (io.panic "checkout port failed")])
    ;; Different connector FamilyPolicy (OnlyV4 vs default V6ThenV4) MUST NOT reuse!
    (let
      [v4-cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.default-phase-deadlines)
          8
          64
          1024
          1024)]
      (match (pool.pool-checkout-origin-with-config!
        (&mut p)
        (&mut state)
        (& o-a1)
        v4-cfg
        (caps))
        [(HttpPoolLeased lease)
          (expect
            (not (pool.lease-reused? (& lease)))
            "different family policy isolated")
          (expect (pool.pool-return! (&mut p) lease tick) "returned v4")]
        [(HttpPoolCheckoutErr _) (io.panic "checkout v4 failed")]))
    (let
      [stats (pool.pool-close! p)]
      (expect (= stats.connects 4) "4 distinct partitions connected")
      (expect (= stats.reuses 1) "1 canonical reuse")
      (expect (= stats.closes 4) "all 4 closed on pool-close!")
      (expect (= stats.active 0) "0 active")
      (expect (= stats.idle 0) "0 idle")
      (expect (= open-count 0) "0 leaked sockets"))))

;; 3. Caps, PoolExhausted, cross-origin oldest eviction, idle/age/lifetime/request caps
(define (test-caps-and-evictions) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [base (pool.default-pool-config)]
    ;; max-total=3, max-per-origin=2, max-idle-total=2, max-idle-per-origin=2,
    ;; max-idle-age=50, max-lifetime=200, max-requests=2
    [cfg (pool.HttpPoolConfig 3 2 2 2 50 200 2 base.connector base.exchange)]
    [p (make-pool-ok cfg)]
    [o-a (url.http-url-origin (& (parse-url "http://a.test/")))]
    [o-b (url.http-url-origin (& (parse-url "http://b.test/")))]
    [o-c (url.http-url-origin (& (parse-url "http://c.test/")))]
    ;; Per-origin saturation (2 active on a.test -> 3rd gets PoolExhausted)
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-a) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "a1")]
      [(HttpPoolLeased l1)
        (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-a) (caps))
          [(HttpPoolCheckoutErr _)
            (pool.pool-discard! (&mut p) l1)
            (io.panic "a2")]
          [(HttpPoolLeased l2)
            (match (pool.pool-checkout-origin!
              (&mut p)
              (&mut state)
              (& o-a)
              (caps))
              [(HttpPoolCheckoutErr (PoolExhausted orig))
                (expect
                  (string.eq orig "http://a.test:80")
                  "per-origin exhausted")]
              [(HttpPoolCheckoutErr _)
                (io.panic "expected PoolExhausted per-origin")]
              [(HttpPoolLeased l3)
                (pool.pool-discard! (&mut p) l3)
                (io.panic "should have saturated per-origin")])
            ;; Global saturation: 2 on A + 1 on B = 3 -> C gets PoolExhausted
            (match (pool.pool-checkout-origin!
              (&mut p)
              (&mut state)
              (& o-b)
              (caps))
              [(HttpPoolCheckoutErr _) (io.panic "b1")]
              [(HttpPoolLeased l3)
                (match (pool.pool-checkout-origin!
                  (&mut p)
                  (&mut state)
                  (& o-c)
                  (caps))
                  [(HttpPoolCheckoutErr (PoolExhausted orig))
                    (expect
                      (string.eq orig "http://c.test:80")
                      "global exhausted")]
                  [(HttpPoolCheckoutErr _)
                    (io.panic "expected PoolExhausted global")]
                  [(HttpPoolLeased l4)
                    (pool.pool-discard! (&mut p) l4)
                    (io.panic "should have saturated global")])
                ;; Return l1 at t=1000, l2 at t=1010, l3 at t=1020:
                ;; max-idle-total=2 -> returning l3 evicts oldest (l1, tok 1)!
                (expect (pool.pool-return! (&mut p) l1 1000) "ret l1")
                (expect (pool.pool-return! (&mut p) l2 1010) "ret l2")
                (expect (pool.pool-return! (&mut p) l3 1020) "ret l3 evicts l1")
                (let
                  [s (pool.pool-stats (& p))]
                  (expect (= s.idle 2) "max-idle-total enforced")
                  (expect (= s.evictions 1) "1 eviction")
                  (expect
                    (= (array-ref sock-closed-order 0) 1)
                    "oldest tok 1 evicted first"))])])])
    ;; Cross-origin eviction when active + idle hits max-total=3:
    ;; Currently 2 idle (tok 2 on A @ 1010, tok 3 on B @ 1020), 0 active.
    ;; Checkout C (1 active + 2 idle = 3), then checkout C again (needs active=2 -> evicts oldest idle tok 2!).
    (set! tick 1025)
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-c) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "c1")]
      [(HttpPoolLeased lc1)
        (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-c) (caps))
          [(HttpPoolCheckoutErr _)
            (pool.pool-discard! (&mut p) lc1)
            (io.panic "c2")]
          [(HttpPoolLeased lc2)
            (let
              [s (pool.pool-stats (& p))]
              (expect (= s.active 2) "2 active on c")
              (expect (= s.idle 1) "cross-origin oldest idle evicted")
              (expect
                (= (array-ref sock-closed-order 1) 2)
                "tok 2 evicted before tok 3"))
            (pool.pool-discard! (&mut p) lc1)
            (pool.pool-discard! (&mut p) lc2)])])
    ;; Idle age expiration: tok 3 was idle since 1020, max-idle-age=50 -> at t=1070 pruned!
    (set! tick 1070)
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-b) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "b after expiry")]
      [(HttpPoolLeased lb)
        (expect (not (pool.lease-reused? (& lb))) "expired idle not reused")
        ;; Lifetime expiration on return: created at 1070, max-lifetime=200 -> return at 1270 rejected & closed!
        (expect
          (not (pool.pool-return! (&mut p) lb 1270))
          "lifetime-expired not pooled")])
    ;; max-requests-per-connection=2: req 1 pools, req 2 reuses & closes on completion, req 3 dials fresh!
    (set! tick 1300)
    (let
      [u-a (parse-url "http://a.test/req")]
      [h-a (host-headers "a.test")]
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "req1 failed")]
        [(PoolResponseOk r1)
          (match (pool.pool-response-collect! (&mut p) r1 1024 (caps))
            [(PoolCollectErr _) (io.panic "collect1")]
            [(PoolCollected c1)
              (expect (not c1.reused?) "req1 fresh")
              (expect c1.returned-to-pool? "req1 pooled")])])
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "req2 failed")]
        [(PoolResponseOk r2)
          (match (pool.pool-response-collect! (&mut p) r2 1024 (caps))
            [(PoolCollectErr _) (io.panic "collect2")]
            [(PoolCollected c2)
              (expect c2.reused? "req2 reused")
              (expect
                (not c2.returned-to-pool?)
                "req2 hit max-requests=2 and closed")])])
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "req3 failed")]
        [(PoolResponseOk r3)
          (match (pool.pool-response-collect! (&mut p) r3 1024 (caps))
            [(PoolCollectErr _) (io.panic "collect3")]
            [(PoolCollected c3)
              (expect (not c3.reused?) "req3 fresh after cap")])]))
    (let
      [s (pool.pool-close! p)]
      (expect (= s.active 0) "0 active")
      (expect (= s.idle 0) "0 idle")
      (expect (= s.closes s.connects) "closes == connects")
      (expect (= open-count 0) "0 leaked"))))

;; 4. Idle peek-probe closed and unexpected-data eviction
(define (test-idle-peek-probe) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [p (make-pool-ok (pool.default-pool-config))]
    [o-a (url.http-url-origin (& (parse-url "http://a.test/")))]
    ;; Create 3 connections on a.test: tok 1 (Ready), tok 2 (Closed), tok 3 (UnexpectedData).
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-a) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "t1")]
      [(HttpPoolLeased l1)
        (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-a) (caps))
          [(HttpPoolCheckoutErr _) (io.panic "t2")]
          [(HttpPoolLeased l2)
            (match (pool.pool-checkout-origin!
              (&mut p)
              (&mut state)
              (& o-a)
              (caps))
              [(HttpPoolCheckoutErr _) (io.panic "t3")]
              [(HttpPoolLeased l3)
                (expect (pool.pool-return! (&mut p) l1 1000) "ret1")
                (expect (pool.pool-return! (&mut p) l2 1010) "ret2")
                (expect (pool.pool-return! (&mut p) l3 1020) "ret3")])])])
    ;; Mark tok 3 (newest) = UnexpectedData, tok 2 (middle) = Closed, tok 1 (oldest) = Ready.
    (set! (array-ref sock-peek-mode 3) 2)
    (set! (array-ref sock-peek-mode 2) 1)
    (set! (array-ref sock-peek-mode 1) 0)
    ;; Checkout MUST pop & evict tok 3, pop & evict tok 2, and reuse tok 1!
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-a) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "probe fallthrough failed")]
      [(HttpPoolLeased l)
        (expect (pool.lease-reused? (& l)) "fell through to healthy tok 1")
        (let
          [s (pool.pool-stats (& p))]
          (expect (= s.evictions 2) "2 dead/corrupt idle sockets evicted")
          (expect (= s.closes 2) "2 closed by probe")
          (expect (= s.reuses 1) "1 healthy reuse"))
        (pool.pool-discard! (&mut p) l)])
    ;; Now test when ALL idle sockets fail peek -> dials fresh!
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-a) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "fresh4")]
      [(HttpPoolLeased l4) (expect (pool.pool-return! (&mut p) l4 1030) "ret4")])
    (set! (array-ref sock-peek-mode 4) 1)
    (match (pool.pool-checkout-origin! (&mut p) (&mut state) (& o-a) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "redial5")]
      [(HttpPoolLeased l5)
        (expect
          (not (pool.lease-reused? (& l5)))
          "dialed fresh after probe fail")
        (pool.pool-discard! (&mut p) l5)])
    (let
      [s (pool.pool-close! p)]
      (expect (= s.closes s.connects) "closes == connects")
      (expect (= open-count 0) "0 leaked"))))

;; Helper to seed one idle connection on a.test and return its token id.
(define (seed-idle-a!
  [p : (&mut pool.HttpPool)]
  [state : (&mut resolver.Resolver)]) : i64
  (let
    [o-a (url.http-url-origin (& (parse-url "http://a.test/")))]
    [tok : i64 next-token]
    (match (pool.pool-checkout-origin! p state (& o-a) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "seed checkout failed")]
      [(HttpPoolLeased l)
        (expect (pool.pool-return! p l tick) "seed return failed")
        tok])))

;; 5. Stale-connection retry matrix
(define (test-stale-retry-matrix) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [p (make-pool-ok (pool.default-pool-config))]
    [u-a (parse-url "http://a.test/items?k=secret")]
    [h-a (host-headers "a.test")]
    [ul (encode.default-request-body-limits)]
    ;; 5a. Reused + NoBody (GET) + ConnectionReset before any byte -> retries ONCE onto fresh!
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      (set! (array-ref sock-write-mode tok) 1)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "5a GET stale retry should succeed")]
        [(PoolResponseOk resp)
          (expect (pool.pooled-response-retried? (& resp)) "5a retried?=true")
          (expect (not (pool.pooled-response-reused? (& resp))) "5a fresh conn")
          (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
            [(PoolCollectErr _) (io.panic "5a collect")]
            [(PoolCollected c)
              (expect (= c.head.status.code 200) "5a 200")
              (expect c.retried? "5a collected retried?=true")])])
      (expect (= (pool.pool-stats (& p)).stale-retries 1) "5a stale-retries=1")
      (pool.pool-clear-idle! (&mut p)))
    ;; 5b. Reused + replayable POST bytes (fixed + chunked) + BrokenPipe at 0B -> retries ONCE!
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [payload : byte_buf.ByteBuf (byte_buf.from-string "hello-post")]
      (set! (array-ref sock-write-mode tok) 2)
      (match (pool.pool-post-bytes!
        (&mut p)
        (&mut state)
        (& u-a)
        (http.clone-http-headers (& h-a))
        (byte_buf.as-bytes (& payload))
        false
        ul
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "5b fixed POST stale retry failed")]
        [(PoolResponseOk resp)
          (expect (pool.pooled-response-retried? (& resp)) "5b fixed retried")
          (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
            [(PoolCollectErr _) (io.panic "5b collect")]
            [(PoolCollected c) (expect (= c.head.status.code 200) "5b 200")])])
      (expect (= (pool.pool-stats (& p)).stale-retries 2) "5b stale-retries=2")
      (pool.pool-clear-idle! (&mut p)))
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [payload : byte_buf.ByteBuf (byte_buf.from-string "chunked-put")]
      (set! (array-ref sock-write-mode tok) 1)
      (match (pool.pool-put-bytes!
        (&mut p)
        (&mut state)
        (& u-a)
        (http.clone-http-headers (& h-a))
        (byte_buf.as-bytes (& payload))
        true
        ul
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "5b chunked PUT stale retry failed")]
        [(PoolResponseOk resp)
          (expect (pool.pooled-response-retried? (& resp)) "5b chunked retried")
          (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
            [(PoolCollectErr _) (io.panic "5b chunked collect")]
            [(PoolCollected c)
              (expect (= c.head.status.code 200) "5b chunked 200")])])
      (expect (= (pool.pool-stats (& p)).stale-retries 3) "5b stale-retries=3")
      (pool.pool-clear-idle! (&mut p)))
    ;; 5c. Reused + #7342 HttpBodyFactory (HttpBodyReplay) -> calls body-factory-create twice & succeeds!
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [payload : byte_buf.ByteBuf (byte_buf.from-string "factory-body")]
      [fnew
        (source.body-bytes-factory
          (byte_buf.as-bytes (& payload))
          (source.default-source-limits)
          (http.HttpHeaderPublic)
          2)]
      (set! (array-ref sock-write-mode tok) 1)
      (match fnew
        [(HttpBodyFactoryRejected _ _) (io.panic "5c factory init")]
        [(HttpBodyFactoryReady factory cap-ev)
          (match (pool.pool-request-factory!
            (&mut p)
            (&mut state)
            (http.HttpMethod (byte_buf.from-string "POST"))
            (& u-a)
            (http.clone-http-headers (& h-a))
            (http.HttpRequestBodyFixed 12)
            ul
            (trailer_policy.trailer-policy-empty)
            factory
            (& cap-ev)
            (caps))
            [(PoolFactoryResponseErr _ f _)
              (let
                [_closed (source.body-factory-close f)]
                (io.panic "5c factory stale retry should succeed"))]
            [(PoolFactoryResponseOk resp f _)
              (expect (pool.pooled-response-retried? (& resp)) "5c retried")
              (expect
                (= (source.body-factory-creates (& f)) 2)
                "5c factory created twice")
              (match (source.body-factory-close f)
                [(HttpBodyClosed) unit]
                [_ (io.panic "5c factory close failed")])
              (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
                [(PoolCollectErr _) (io.panic "5c collect")]
                [(PoolCollected c) (expect (= c.head.status.code 200) "5c 200")])])])
      (expect (= (pool.pool-stats (& p)).stale-retries 4) "5c stale-retries=4")
      (pool.pool-clear-idle! (&mut p)))
    ;; 5d. Reused + TrivialZero source -> retries ONCE!
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [empty-desc
        (source.HttpBodyDescriptor
          (source.HttpBodyExact 0)
          (source.default-source-limits)
          (http.HttpHeaderPublic))]
      [empty-bytes : byte_buf.ByteBuf (byte_buf.new)]
      [cap-zero : (source.HttpBodyCapability empty-desc)
        (source.HttpBodyTrivialZero)]
      (set! (array-ref sock-write-mode tok) 2)
      (match (source.body-bytes
        (byte_buf.as-bytes (& empty-bytes))
        (source.default-source-limits)
        (http.HttpHeaderPublic))
        [(HttpBodySourceRejected _ _) (io.panic "5d empty src")]
        [(HttpBodySourceReady src)
          (match (pool.pool-request-source!
            (&mut p)
            (&mut state)
            (http.HttpMethod (byte_buf.from-string "POST"))
            (& u-a)
            (http.clone-http-headers (& h-a))
            (http.HttpRequestBodyFixed 0)
            ul
            (trailer_policy.trailer-policy-empty)
            src
            (& cap-zero)
            (caps))
            [(PoolSourceResponseErr _ _)
              (io.panic "5d TrivialZero retry failed")]
            [(PoolSourceResponseOk resp _)
              (expect (pool.pooled-response-retried? (& resp)) "5d retried")
              (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
                [(PoolCollectErr _) (io.panic "5d collect")]
                [(PoolCollected _) unit])])])
      (expect (= (pool.pool-stats (& p)).stale-retries 5) "5d stale-retries=5")
      (pool.pool-clear-idle! (&mut p)))
    ;; 5e. Fresh dial (reused?=false) + ConnectionReset at 0B -> NEVER retries!
    (let
      [before (pool.pool-stats (& p)).stale-retries]
      (set! next-create-write-mode 1)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseOk r)
          (pool.pool-response-abandon! (&mut p) r)
          (io.panic "5e fresh failure should not succeed")]
        [(PoolResponseErr (PoolTransportError err))
          (expect (= err.phase (connector.HttpPhaseRequestWrite)) "5e phase")
          (expect (= err.kind (connector.IoFailed)) "5e IoFailed")
          (expect
            (string.eq err.origin "http://a.test:80")
            "5e secret-free origin")]
        [(PoolResponseErr _) (io.panic "5e expected PoolTransportError")])
      (expect
        (= (pool.pool-stats (& p)).stale-retries before)
        "5e never retries fresh"))
    ;; 5f. Reused + HttpBodyOneShot + ConnectionReset at 0B -> NEVER retries!
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [before (pool.pool-stats (& p)).stale-retries]
      [payload : byte_buf.ByteBuf (byte_buf.from-string "oneshot")]
      [desc
        (source.HttpBodyDescriptor
          (source.HttpBodyExact 7)
          (source.default-source-limits)
          (http.HttpHeaderPublic))]
      [cap-one : (source.HttpBodyCapability desc) (source.body-one-shot desc)]
      (set! (array-ref sock-write-mode tok) 1)
      (match (source.body-bytes
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic))
        [(HttpBodySourceRejected _ _) (io.panic "5f oneshot src")]
        [(HttpBodySourceReady src)
          (match (pool.pool-request-source!
            (&mut p)
            (&mut state)
            (http.HttpMethod (byte_buf.from-string "POST"))
            (& u-a)
            (http.clone-http-headers (& h-a))
            (http.HttpRequestBodyFixed 7)
            ul
            (trailer_policy.trailer-policy-empty)
            src
            (& cap-one)
            (caps))
            [(PoolSourceResponseOk r _)
              (pool.pool-response-abandon! (&mut p) r)
              (io.panic "5f oneshot must never retry")]
            [(PoolSourceResponseErr (PoolTransportError err) _)
              (expect (= err.kind (connector.IoFailed)) "5f IoFailed")]
            [(PoolSourceResponseErr _ _) (io.panic "5f expected transport err")])])
      (expect
        (= (pool.pool-stats (& p)).stale-retries before)
        "5f never retries OneShot"))
    ;; 5g. Reused + partial write (5B accepted then Reset) -> NEVER retries!
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [before (pool.pool-stats (& p)).stale-retries]
      (set! (array-ref sock-write-mode tok) 3)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseOk r)
          (pool.pool-response-abandon! (&mut p) r)
          (io.panic "5g partial write must never retry")]
        [(PoolResponseErr (PoolTransportError err))
          (expect
            (= err.retry-safety (connector.HttpRetryUnknown))
            "5g retry unknown")]
        [(PoolResponseErr _) (io.panic "5g expected transport err")])
      (expect
        (= (pool.pool-stats (& p)).stale-retries before)
        "5g never retries partial write"))
    ;; 5h. Reused + response byte already observed then Reset -> NEVER retries!
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [before (pool.pool-stats (& p)).stale-retries]
      (set! (array-ref sock-read-mode tok) 3)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseOk r)
          (pool.pool-response-abandon! (&mut p) r)
          (io.panic "5h after response byte must never retry")]
        [(PoolResponseErr (PoolTransportError err))
          (expect
            (= err.phase (connector.HttpPhaseResponseHeader))
            "5h response header phase")]
        [(PoolResponseErr _) (io.panic "5h expected transport err")])
      (expect
        (= (pool.pool-stats (& p)).stale-retries before)
        "5h never retries after response byte"))
    ;; 5i. Reused fails at 0B AND retry fresh ALSO fails at 0B -> retries AT MOST ONCE!
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [before (pool.pool-stats (& p)).stale-retries]
      [before-connects (pool.pool-stats (& p)).connects]
      (set! (array-ref sock-write-mode tok) 1)
      (set! next-create-write-mode 1)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseOk r)
          (pool.pool-response-abandon! (&mut p) r)
          (io.panic "5i second failure must fail")]
        [(PoolResponseErr (PoolTransportError _)) unit]
        [(PoolResponseErr _) (io.panic "5i expected transport err")])
      (expect
        (= (pool.pool-stats (& p)).stale-retries (+ before 1))
        "5i exactly 1 retry")
      (expect
        (= (pool.pool-stats (& p)).connects (+ before-connects 1))
        "5i exactly 1 fresh dial"))
    (let
      [s (pool.pool-close! p)]
      (expect (= s.closes s.connects) "5 closes == connects")
      (expect (= open-count 0) "5 no leaks"))))

;; 6. Reusability gate: reusable vs preflight rejected vs Connection: close,
;; close-delimited, abandon, framing error, early response during upload
(define (test-reusability-gate) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [p (make-pool-ok (pool.default-pool-config))]
    [u-a (parse-url "http://a.test/gate")]
    [h-a (host-headers "a.test")]
    [ul (encode.default-request-body-limits)]
    ;; 6a. Preflight HttpExchangeRejected returns idle connection untouched to pool!
    (let
      [_tok (seed-idle-a! (&mut p) (&mut state))]
      [bad-h
        (http.headers-append
          (http.clone-http-headers (& h-a))
          (make-header "authorization" "Bearer super-secret"))]
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        bad-h
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseOk r)
          (pool.pool-response-abandon! (&mut p) r)
          (io.panic "6a Authorization must be rejected")]
        [(PoolResponseErr
            (PoolExchangeRejected (HttpExchangeDedicatedAuthorization) orig))
          (expect (string.eq orig "http://a.test:80") "6a secret-free origin")]
        [(PoolResponseErr _) (io.panic "6a expected DedicatedAuthorization")])
      (let
        [s (pool.pool-stats (& p))]
        (expect (= s.idle 1) "6a preflight rejected conn returned to pool")
        (expect (= s.closes 0) "6a preflight rejected conn not closed"))
      (pool.pool-clear-idle! (&mut p)))
    ;; 6b. Connection: close response -> NOT pooled!
    (set!
      default-rx
      "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nhi")
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr _) (io.panic "6b req")]
      [(PoolResponseOk r)
        (match (pool.pool-response-collect! (&mut p) r 1024 (caps))
          [(PoolCollectErr _) (io.panic "6b collect")]
          [(PoolCollected c)
            (expect (not c.returned-to-pool?) "6b Connection: close not pooled")])])
    (expect (= (pool.pool-stats (& p)).idle 0) "6b idle=0")
    ;; 6c. Close-delimited response body -> NOT pooled!
    (set! default-rx "HTTP/1.1 200 OK\r\n\r\nclose-body")
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr _) (io.panic "6c req")]
      [(PoolResponseOk r)
        (match (pool.pool-response-collect! (&mut p) r 1024 (caps))
          [(PoolCollectErr _) (io.panic "6c collect")]
          [(PoolCollected c)
            (expect (not c.returned-to-pool?) "6c close-delimited not pooled")
            (expect
              (string.eq
                (byte_buf.bytes-to-string (byte_buf.as-bytes (& c.body)))
                "close-body")
              "6c body")])])
    (expect (= (pool.pool-stats (& p)).idle 0) "6c idle=0")
    ;; 6d. Abandoned body -> NOT pooled, active released!
    (set! default-rx "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr _) (io.panic "6d req")]
      [(PoolResponseOk r) (pool.pool-response-abandon! (&mut p) r)])
    (expect (= (pool.pool-stats (& p)).active 0) "6d active=0")
    (expect (= (pool.pool-stats (& p)).idle 0) "6d idle=0")
    ;; 6e. Framing / syntax error -> PoolProtocolError, NOT pooled!
    (set! default-rx "GARBAGE\r\n\r\n")
    (set! next-create-read-mode 6)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseOk r)
        (pool.pool-response-abandon! (&mut p) r)
        (io.panic "6e garbage must fail")]
      [(PoolResponseErr (PoolProtocolError terr _))
        (expect (= terr.phase (connector.HttpPhaseResponseHeader)) "6e phase")
        (expect (string.eq terr.origin "http://a.test:80") "6e origin")]
      [(PoolResponseErr _) (io.panic "6e expected PoolProtocolError")])
    (expect (= (pool.pool-stats (& p)).idle 0) "6e idle=0")
    ;; 6f. Early 413 response during upload -> NOT pooled!
    (set! default-rx "")
    (set! next-create-write-mode 6)
    (let
      [payload : byte_buf.ByteBuf (byte_buf.from-string "large-payload-body")]
      (match (pool.pool-post-bytes!
        (&mut p)
        (&mut state)
        (& u-a)
        (http.clone-http-headers (& h-a))
        (byte_buf.as-bytes (& payload))
        false
        ul
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "6f early 413 should return response")]
        [(PoolResponseOk r)
          (expect
            (= (pool.pooled-response-head (& r)).status.code 413)
            "6f 413")
          (match (pool.pool-response-collect! (&mut p) r 1024 (caps))
            [(PoolCollectErr _) (io.panic "6f collect")]
            [(PoolCollected c)
              (expect
                (not c.returned-to-pool?)
                "6f early response during upload not pooled")
              (expect
                (string.eq
                  (byte_buf.bytes-to-string (byte_buf.as-bytes (& c.body)))
                  "stop")
                "6f body")])]))
    (expect (= (pool.pool-stats (& p)).idle 0) "6f idle=0")
    (let
      [s (pool.pool-close! p)]
      (expect (= s.closes s.connects) "6 closes == connects")
      (expect (= open-count 0) "6 no leaks"))))

;; 7. Every distinct phase timeout + cancellation + secret-free HttpTransportError
(define (test-phase-timeouts-and-cancellations) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [base (pool.default-pool-config)]
    [deadlines
      (connector.HttpPhaseDeadlines
        20
        30
        40
        50
        25
        70
        (connector.HttpNoOverallDeadline))]
    [conn-cfg
      (connector.HttpConnectorConfig
        (connector.HttpPlainTcp)
        (policy.V6ThenV4)
        deadlines
        8
        64
        1024
        1024)]
    [p
      (make-pool-ok
        (pool.HttpPoolConfig 8 4 4 2 60000 300000 100 conn-cfg base.exchange))]
    [u-dns (parse-url "http://unknown.test/secret?tok=abc")]
    [u-a (parse-url "http://a.test/secret/path?token=supersecret")]
    [h-dns (host-headers "unknown.test")]
    [h-a (host-headers "a.test")]
    ;; 7a. DNS timeout
    (set! dns-mode 1)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-dns)
      (http.clone-http-headers (& h-dns))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (PoolTransportError err))
        (expect (= err.phase (connector.HttpPhaseDns)) "7a dns phase")
        (expect (= err.kind (connector.TimedOut)) "7a dns timeout")
        (expect
          (string.eq err.origin "http://unknown.test:80")
          "7a secret-free")]
      [_ (io.panic "7a expected dns timeout")])
    ;; 7b. DNS cancel
    (set! dns-mode 2)
    (set! canceled? false)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-dns)
      (http.clone-http-headers (& h-dns))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (PoolTransportError err))
        (expect (= err.phase (connector.HttpPhaseDns)) "7b dns phase")
        (expect (= err.kind (connector.Canceled)) "7b dns cancel")
        (expect
          (string.eq err.origin "http://unknown.test:80")
          "7b secret-free")]
      [_ (io.panic "7b expected dns cancel")])
    (set! dns-mode 0)
    (set! canceled? false)
    ;; 7c. Connect timeout
    (set! connect-mode 1)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (PoolTransportError err))
        (expect (= err.phase (connector.HttpPhaseConnect)) "7c connect phase")
        (expect (= err.kind (connector.TimedOut)) "7c connect timeout")
        (expect (string.eq err.origin "http://a.test:80") "7c secret-free")]
      [_ (io.panic "7c expected connect timeout")])
    ;; 7d. Connect cancel
    (set! connect-mode 2)
    (set! canceled? false)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (PoolTransportError err))
        (expect (= err.phase (connector.HttpPhaseConnect)) "7d connect phase")
        (expect (= err.kind (connector.Canceled)) "7d connect cancel")]
      [_ (io.panic "7d expected connect cancel")])
    (set! connect-mode 0)
    (set! canceled? false)
    ;; 7e. RequestWrite timeout
    (set! next-create-write-mode 4)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (PoolTransportError err))
        (expect
          (= err.phase (connector.HttpPhaseRequestWrite))
          "7e write phase")
        (expect (= err.kind (connector.TimedOut)) "7e write timeout")
        (expect (string.eq err.origin "http://a.test:80") "7e secret-free")]
      [_ (io.panic "7e expected write timeout")])
    ;; 7f. RequestWrite cancel
    (set! next-create-write-mode 5)
    (set! canceled? false)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (PoolTransportError err))
        (expect
          (= err.phase (connector.HttpPhaseRequestWrite))
          "7f write phase")
        (expect (= err.kind (connector.Canceled)) "7f write cancel")]
      [_ (io.panic "7f expected write cancel")])
    (set! canceled? false)
    ;; 7g. ResponseHeader timeout (verifies retuned response-header deadline!)
    (set! next-create-read-mode 1)
    (let
      [t0 tick]
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr (PoolTransportError err))
          (expect
            (= err.phase (connector.HttpPhaseResponseHeader))
            "7g header phase")
          (expect (= err.kind (connector.TimedOut)) "7g header timeout")
          (expect (= last-read-deadline (+ t0 50)) "7g retuned header deadline")
          (expect (string.eq err.origin "http://a.test:80") "7g secret-free")]
        [_ (io.panic "7g expected header timeout")]))
    ;; 7h. ResponseHeader cancel
    (set! next-create-read-mode 2)
    (set! canceled? false)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (PoolTransportError err))
        (expect
          (= err.phase (connector.HttpPhaseResponseHeader))
          "7h header phase")
        (expect (= err.kind (connector.Canceled)) "7h header cancel")]
      [_ (io.panic "7h expected header cancel")])
    (set! canceled? false)
    ;; 7i. ResponseBody idle timeout
    (set! default-rx "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")
    (set! next-create-read-mode 4)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr _) (io.panic "7i head should succeed")]
      [(PoolResponseOk r)
        (match (pool.pool-response-collect! (&mut p) r 1024 (caps))
          [(PoolCollectErr (PoolTransportError err))
            (expect
              (= err.phase (connector.HttpPhaseResponseBody))
              "7i body phase")
            (expect (= err.kind (connector.TimedOut)) "7i body idle timeout")
            (expect (string.eq err.origin "http://a.test:80") "7i secret-free")]
          [_ (io.panic "7i expected body idle timeout")])])
    ;; 7j. ResponseBody overall timeout (dripping 2 bytes every 30ms exceeds 70ms overall)
    (set! default-rx "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabcdefghij")
    (set! next-create-read-mode 5)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr _) (io.panic "7j head should succeed")]
      [(PoolResponseOk r)
        (match (pool.pool-response-collect! (&mut p) r 1024 (caps))
          [(PoolCollectErr (PoolTransportError err))
            (expect
              (= err.phase (connector.HttpPhaseResponseBody))
              "7j body phase")
            (expect (= err.kind (connector.TimedOut)) "7j body overall timeout")]
          [_ (io.panic "7j expected body overall timeout")])])
    ;; 7k. ResponseBody cancel
    (set! default-rx "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nab")
    (set! next-create-read-mode 4)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr _) (io.panic "7k head should succeed")]
      [(PoolResponseOk r)
        (set! canceled? true)
        (match (pool.pool-response-collect! (&mut p) r 1024 (caps))
          [(PoolCollectErr (PoolTransportError err))
            (expect
              (= err.phase (connector.HttpPhaseResponseBody))
              "7k body phase")
            (expect (= err.kind (connector.Canceled)) "7k body cancel")]
          [_ (io.panic "7k expected body cancel")])])
    (set! canceled? false)
    (let
      [s (pool.pool-close! p)]
      (expect (= s.active 0) "7 active=0")
      (expect (= s.idle 0) "7 idle=0")
      (expect (= s.closes s.connects) "7 closes == connects")
      (expect (= open-count 0) "7 no leaks"))))

;; 8. #7183 redirect plans, #7339 origin-auth targets, 407 ProxyUnsupported, https rejection
;; One credential for the `Basic realm="r"` challenge of http://a.test.
(define (auth-provide [request : (& request (oauth.ProviderRequest r c))]) : oauth.ProviderResult
  (let
    [text : String "Basic dXNlcjpwYXNz"]
    (match (secret.bytes-from-bytes
      (byte_buf.str-as-bytes (& text))
      (string-length text))
      [(SecretBytesOk owner)
        (oauth.Supply
          (wire.credential
            (url.http-url-origin (& (parse-url "http://a.test/")))
            0
            true
            (byte_buf.from-string "r")
            owner))]
      [_ (oauth.ProviderFailed)])))

(define (auth-control [_interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
  (exchange.HttpExchangeContinue))

(define (auth-session) : oauth.AuthSession
  (match (oauth.new-session (oauth.default-driver-limits))
    [(SessionReady session) session]
    [(BadSessionLimits) (io.panic "8b session")]))

;; Answer GET http://a.test/private?k=1 with a 401 and authorize it.
(define (challenge-frame!
  [p : (&mut pool.HttpPool)]
  [state : (&mut resolver.Resolver)]
  [session : (&mut oauth.AuthSession)]) : wire.AuthFrame
  (set!
    default-rx
    "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"r\"\r\nContent-Length: 0\r\n\r\n")
  (let
    [prov
      (array
        (redirect.HttpRedirectProvenance
          (redirect.HttpRedirectCaller)
          false
          false))]
    [req
      (match (redirect.redirect-request
        (parse-url "http://a.test/private?k=1")
        (http.HttpMethod (byte_buf.from-string "GET"))
        (http.HttpRequestPlanNone)
        (host-headers "a.test")
        (& prov))
        [(HttpRedirectRequestOk r) r]
        [_ (io.panic "8b redirect-request")])]
    [action : redirect.HttpRedirectBodyAction (redirect.HttpRedirectBodyNone)]
    (match (pool.pool-request!
      p
      state
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& req.url)
      (host-headers "a.test")
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseOk r)
        (match (oauth.authorize-with
          session
          (& req)
          (& action)
          (exchange.ExchangeBodyless)
          (pool.pool-response-into-challenge! p r)
          (&
            (oauth.AuthProvider
              (oauth.CredentialProvider auth-provide)
              auth-control)))
          [(AuthRetry frame) frame]
          [_ (io.panic "8b challenge not authorized")])]
      [(PoolResponseErr _) (io.panic "8b challenge request")])))

(define (test-plans-proxy-and-https) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [p (make-pool-ok (pool.default-pool-config))]
    ;; 8a. Approved #7183 redirect plan succeeds & pools; tampered fails closed (UnapprovedTarget, 0 dials)!
    (let
      [u1 (parse-url "http://a.test:8080/start")]
      [h1 (host-headers "a.test:8080")]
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
          h1
          (& prov))
          [(HttpRedirectRequestOk r) r]
          [_ (io.panic "8a redirect-request")])]
      [resp-wire : String
        "HTTP/1.1 302 Found\r\nLocation: http://b.test:8081/next?x=1\r\nContent-Length: 0\r\n\r\n"]
      [parser
        (match (head.response-parser-new
          (http.default-head-limits)
          (http.HttpResponseToOther)
          (http.HttpConnectDenied))
          [(HttpResponseParserNewOk ps) ps]
          [_ (io.panic "8a parser")])]
      [resp-head
        (match (head.response-parser-feed
          parser
          (byte_buf.str-as-bytes (& resp-wire)))
          [(HttpResponseFeedComplete h _) h]
          [_ (io.panic "8a parse 302")])]
      [plan
        (match (redirect.plan-redirect
          (& req)
          (& resp-head)
          (& (redirect.default-redirect-policy))
          (& (redirect.redirect-history-empty)))
          [(HttpRedirectFreshExchange pl) pl]
          [_ (io.panic "8a plan-redirect")])]
      (match (pool.pool-request-redirect!
        (&mut p)
        (&mut state)
        (& plan)
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "8a approved redirect failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (caps))
            [(PoolCollectErr _) (io.panic "8a collect")]
            [(PoolCollected c)
              (expect (= c.head.status.code 200) "8a 200")
              (expect c.returned-to-pool? "8a pooled")])])
      ;; Tamper with plan.origin -> MUST reject with UnapprovedTarget and 0 new dials!
      (let
        [before-creates total-creates]
        (set!
          plan.origin
          (url.http-url-origin (& (parse-url "http://c.test:9000/"))))
        (match (pool.pool-request-redirect!
          (&mut p)
          (&mut state)
          (& plan)
          (trailer_policy.trailer-policy-empty)
          (caps))
          [(PoolResponseErr (PoolTransportError err))
            (expect
              (= err.phase (connector.HttpPhasePolicy))
              "8a tampered phase")
            (expect
              (= err.kind (connector.UnapprovedTarget))
              "8a UnapprovedTarget")]
          [_ (io.panic "8a tampered plan must fail")])
        (expect (= total-creates before-creates) "8a tampered opens 0 sockets")))
    ;; 8b. A #7339 origin-auth frame goes out on a fresh dial and its response
    ;; pools; a malformed target wipes the frame and opens nothing.
    (let
      [o-a (url.http-url-origin (& (parse-url "http://a.test/")))]
      [good-t : byte_buf.ByteBuf (byte_buf.from-string "/private?k=1")]
      [bad-t : byte_buf.ByteBuf (byte_buf.from-string "/bad#frag")]
      [session (auth-session)]
      [frame (challenge-frame! (&mut p) (&mut state) (&mut session))]
      [before-creates total-creates]
      (set! default-rx "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
      (match (pool.pool-request-auth-frame!
        (&mut p)
        (&mut state)
        (&mut session)
        (& o-a)
        (byte_buf.as-bytes (& good-t))
        frame
        (pool.PoolAuthNoBody)
        (caps))
        [(PoolAuthResponse r body)
          (pool.drop-pool-auth-body body)
          (expect
            (= total-creates (+ before-creates 1))
            "8b frame uses a fresh dial")
          (match (pool.pool-response-collect! (&mut p) r 1024 (caps))
            [(PoolCollectErr _) (io.panic "8b collect")]
            [(PoolCollected c)
              (expect (= c.head.status.code 200) "8b 200")
              (expect c.returned-to-pool? "8b pooled")])]
        [_ (io.panic "8b auth frame failed")])
      (let
        [retry-session (auth-session)]
        [retry-frame
          (challenge-frame! (&mut p) (&mut state) (&mut retry-session))]
        [before-creates total-creates]
        (match (pool.pool-request-auth-frame!
          (&mut p)
          (&mut state)
          (&mut retry-session)
          (& o-a)
          (byte_buf.as-bytes (& bad-t))
          retry-frame
          (pool.PoolAuthNoBody)
          (caps))
          [(PoolAuthFailed (PoolTransportError err) body)
            (pool.drop-pool-auth-body body)
            (expect (= err.phase (connector.HttpPhasePolicy)) "8b bad phase")
            (expect
              (= err.kind (connector.UnapprovedTarget))
              "8b UnapprovedTarget")]
          [_ (io.panic "8b bad auth target must fail")])
        (expect (= total-creates before-creates) "8b malformed opens 0 sockets")))
    ;; 8c. 407 Proxy Authentication Required -> ProxyUnsupported, stream closed, NEVER pooled!
    (pool.pool-clear-idle! (&mut p))
    (set!
      default-rx
      "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"corp\"\r\nContent-Length: 0\r\n\r\n")
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& (parse-url "http://a.test/secret?tok=1"))
      (host-headers "a.test")
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (ProxyUnsupported orig))
        (expect (string.eq orig "http://a.test:80") "8c 407 secret-free origin")]
      [_ (io.panic "8c expected ProxyUnsupported on 407")])
    (expect (= (pool.pool-stats (& p)).idle 0) "8c 407 never pooled")
    (expect (= (pool.pool-stats (& p)).active 0) "8c 407 active=0")
    ;; 8d. 200 OK carrying Proxy-Authenticate -> ALSO ProxyUnsupported!
    (set!
      default-rx
      "HTTP/1.1 200 OK\r\nProxy-Authenticate: Basic realm=\"corp\"\r\nContent-Length: 2\r\n\r\nok")
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& (parse-url "http://a.test/ok"))
      (host-headers "a.test")
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr (ProxyUnsupported orig))
        (expect
          (string.eq orig "http://a.test:80")
          "8d Proxy-Authenticate origin")]
      [_ (io.panic "8d expected ProxyUnsupported on Proxy-Authenticate")])
    (expect
      (= (pool.pool-stats (& p)).idle 0)
      "8d Proxy-Authenticate never pooled")
    ;; 8e. https fail-closed rejection (UnsupportedTransport, 0 sockets opened!)
    (let
      [before-creates total-creates]
      [u-https (parse-url "https://a.test/secret?tok=999")]
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-https)
        (host-headers "a.test")
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr (PoolTransportError err))
          (expect (= err.phase (connector.HttpPhasePolicy)) "8e https phase")
          (expect
            (= err.kind (connector.UnsupportedTransport))
            "8e UnsupportedTransport")
          (expect
            (string.eq err.origin "https://a.test:443")
            "8e secret-free https origin")
          (expect
            (= err.disposition (connector.HttpDispositionNotOpened))
            "8e not opened")]
        [_ (io.panic "8e https must fail closed")])
      (expect (= total-creates before-creates) "8e https opens 0 sockets"))
    (let
      [s (pool.pool-close! p)]
      (expect (= s.closes s.connects) "8 closes == connects")
      (expect (= open-count 0) "8 no leaks"))))

;; 9. Two-client isolation and deterministic lexical cleanup
(define (test-two-client-isolation-and-cleanup) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [p1 (make-pool-ok (pool.default-pool-config))]
    [p2 (make-pool-ok (pool.default-pool-config))]
    [o-a (url.http-url-origin (& (parse-url "http://a.test/")))]
    (match (pool.pool-checkout-origin! (&mut p1) (&mut state) (& o-a) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "9 p1")]
      [(HttpPoolLeased l1)
        (expect (pool.pool-return! (&mut p1) l1 tick) "9 return to p1")])
    ;; p2 MUST NOT see p1's idle connection!
    (match (pool.pool-checkout-origin! (&mut p2) (&mut state) (& o-a) (caps))
      [(HttpPoolCheckoutErr _) (io.panic "9 p2")]
      [(HttpPoolLeased l2)
        (expect (not (pool.lease-reused? (& l2))) "9 p2 isolated from p1")
        ;; Attempting to return p2's lease into p1 MUST fail & close the socket, not enter p1!
        (expect
          (not (pool.pool-return! (&mut p1) l2 tick))
          "9 cross-pool return rejected")
        (expect (= (pool.pool-stats (& p1)).idle 1) "9 p1 idle unchanged")])
    ;; Verify lexical `:cleanup` (close-pool) closes remaining idle sockets!
    (pool.close-pool p1)
    (pool.close-pool p2)
    (expect (= open-count 0) "9 lexical close-pool closed all sockets")
    (expect (= total-closes total-creates) "9 total-closes == total-creates")))

;; 10. Regression tests: #7342 capability validation, body trickle/stall refresh,
;;     i64::MAX collect bound, and warm-pool expired absolute overall checkout.
(define (test-review-regressions) : unit
  (reset-net!)
  (let
    [state (make-resolver)]
    [u-a (parse-url "http://a.test/review")]
    [o-a (url.http-url-origin (& u-a))]
    [h-a (host-headers "a.test")]
    [ul (encode.default-request-body-limits)]
    [p (make-pool-ok (pool.default-pool-config))]
    ;; 10a. Mismatched #7342 capabilities rejected BEFORE I/O with clean source close.
    ;; Seed a warm idle socket set to fail with ConnectionReset so any accidental I/O
    ;; or stale retry would touch the socket or increment stale-retries.
    (let
      [tok (seed-idle-a! (&mut p) (&mut state))]
      [before-creates total-creates]
      [before-retries (pool.pool-stats (& p)).stale-retries]
      [payload : byte_buf.ByteBuf (byte_buf.from-string "payload")]
      [empty-bytes : byte_buf.ByteBuf (byte_buf.new)]
      [cap-none : (source.HttpBodyCapability payload) (source.HttpBodyNoBody)]
      [cap-zero : (source.HttpBodyCapability payload)
        (source.HttpBodyTrivialZero)]
      (set! (array-ref sock-write-mode tok) 1)
      ;; Non-empty fixed source paired with HttpBodyNoBody -> rejected before I/O.
      (match (source.body-bytes
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic))
        [(HttpBodySourceRejected _ _) (io.panic "10a fixed src")]
        [(HttpBodySourceReady src)
          (match (pool.pool-request-source!
            (&mut p)
            (&mut state)
            (http.HttpMethod (byte_buf.from-string "POST"))
            (& u-a)
            (http.clone-http-headers (& h-a))
            (http.HttpRequestBodyFixed 7)
            ul
            (trailer_policy.trailer-policy-empty)
            src
            (& cap-none)
            (caps))
            [(PoolSourceResponseOk r _)
              (pool.pool-response-abandon! (&mut p) r)
              (io.panic "10a fixed+NoBody must reject")]
            [(PoolSourceResponseErr
              (PoolExchangeRejected (HttpExchangeInvalidSource) orig)
              report)
              (expect (string.eq orig "http://a.test:80") "10a1 origin")
              (expect (= report.counts.closes 1) "10a1 closed")
              (expect (= report.counts.produced 0) "10a1 0 produced")]
            [(PoolSourceResponseErr _ _)
              (io.panic "10a1 expected HttpExchangeInvalidSource")])])
      ;; Non-empty fixed source paired with HttpBodyTrivialZero -> rejected before I/O.
      (match (source.body-bytes
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic))
        [(HttpBodySourceRejected _ _) (io.panic "10a2 fixed src")]
        [(HttpBodySourceReady src)
          (match (pool.pool-request-source!
            (&mut p)
            (&mut state)
            (http.HttpMethod (byte_buf.from-string "POST"))
            (& u-a)
            (http.clone-http-headers (& h-a))
            (http.HttpRequestBodyFixed 7)
            ul
            (trailer_policy.trailer-policy-empty)
            src
            (& cap-zero)
            (caps))
            [(PoolSourceResponseOk r _)
              (pool.pool-response-abandon! (&mut p) r)
              (io.panic "10a2 fixed+TrivialZero must reject")]
            [(PoolSourceResponseErr
              (PoolExchangeRejected (HttpExchangeInvalidSource) orig)
              report)
              (expect (string.eq orig "http://a.test:80") "10a2 origin")
              (expect (= report.counts.closes 1) "10a2 closed")]
            [(PoolSourceResponseErr _ _)
              (io.panic "10a2 expected HttpExchangeInvalidSource")])])
      ;; Chunked script source paired with HttpBodyNoBody and HttpBodyTrivialZero -> rejected before I/O.
      (let
        [empty-names : http.HttpHeaderNameSet (http.header-name-set-empty)]
        [chunked-desc
          (source.HttpBodyDescriptor
            (source.HttpBodyChunked
              (http.Http11ChunkedAuthorized)
              (& empty-names))
            (source.default-source-limits)
            (http.HttpHeaderPublic))]
        [steps : (__tl_dyn-array source.HttpBodyScriptStep)
          (__tl_make-array source.HttpBodyScriptStep 0)]
        [fin : source.HttpBodyProducerFinish
          (source.HttpBodyProducerTrailers (http.headers-empty))]
        (__tl_array-push! steps (source.HttpBodyScriptRun (cast 97 : u8) 5))
        (__tl_array-push! steps (source.HttpBodyScriptEnd))
        (let
          [step-slice (slice-view (& steps) 0 (array-length steps))]
          [script (source.HttpBodyScript step-slice (& fin) (cast 0 : u16))]
          (match (source.body-script chunked-desc script)
            [(HttpBodySourceRejected _ _) (io.panic "10a3 chunked src")]
            [(HttpBodySourceReady src)
              (match (pool.pool-request-source!
                (&mut p)
                (&mut state)
                (http.HttpMethod (byte_buf.from-string "POST"))
                (& u-a)
                (http.clone-http-headers (& h-a))
                (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
                ul
                (trailer_policy.trailer-policy-empty)
                src
                (& cap-none)
                (caps))
                [(PoolSourceResponseOk r _)
                  (pool.pool-response-abandon! (&mut p) r)
                  (io.panic "10a3 chunked+NoBody must reject")]
                [(PoolSourceResponseErr
                    (PoolExchangeRejected (HttpExchangeInvalidSource) _)
                    report)
                  (expect (= report.counts.closes 1) "10a3 closed")]
                [(PoolSourceResponseErr _ _)
                  (io.panic "10a3 expected HttpExchangeInvalidSource")])])
          (match (source.body-script chunked-desc script)
            [(HttpBodySourceRejected _ _) (io.panic "10a4 chunked src")]
            [(HttpBodySourceReady src)
              (match (pool.pool-request-source!
                (&mut p)
                (&mut state)
                (http.HttpMethod (byte_buf.from-string "POST"))
                (& u-a)
                (http.clone-http-headers (& h-a))
                (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
                ul
                (trailer_policy.trailer-policy-empty)
                src
                (& cap-zero)
                (caps))
                [(PoolSourceResponseOk r _)
                  (pool.pool-response-abandon! (&mut p) r)
                  (io.panic "10a4 chunked+TrivialZero must reject")]
                [(PoolSourceResponseErr
                    (PoolExchangeRejected (HttpExchangeInvalidSource) _)
                    report)
                  (expect (= report.counts.closes 1) "10a4 closed")]
                [(PoolSourceResponseErr _ _)
                  (io.panic "10a4 expected HttpExchangeInvalidSource")])])))
      ;; Cross-mismatch: Exact(0) + Fixed(0) paired with HttpBodyNoBody -> rejected before I/O.
      (match (source.body-bytes
        (byte_buf.as-bytes (& empty-bytes))
        (source.default-source-limits)
        (http.HttpHeaderPublic))
        [(HttpBodySourceRejected _ _) (io.panic "10a5 zero src")]
        [(HttpBodySourceReady src)
          (match (pool.pool-request-source!
            (&mut p)
            (&mut state)
            (http.HttpMethod (byte_buf.from-string "POST"))
            (& u-a)
            (http.clone-http-headers (& h-a))
            (http.HttpRequestBodyFixed 0)
            ul
            (trailer_policy.trailer-policy-empty)
            src
            (& cap-none)
            (caps))
            [(PoolSourceResponseOk r _)
              (pool.pool-response-abandon! (&mut p) r)
              (io.panic "10a5 Fixed0+NoBody must reject")]
            [(PoolSourceResponseErr
                (PoolExchangeRejected (HttpExchangeInvalidSource) _)
                report)
              (expect (= report.counts.closes 1) "10a5 closed")]
            [(PoolSourceResponseErr _ _)
              (io.panic "10a5 expected HttpExchangeInvalidSource")])])
      ;; Cross-mismatch: HttpBodyNone + HttpRequestBodyNone paired with HttpBodyTrivialZero -> rejected before I/O.
      (let
        [none-desc
          (source.HttpBodyDescriptor
            (source.HttpBodyNone)
            (source.default-source-limits)
            (http.HttpHeaderPublic))]
        (match (source.body-empty none-desc)
          [(HttpBodySourceRejected _ _) (io.panic "10a6 none src")]
          [(HttpBodySourceReady src)
            (match (pool.pool-request-source!
              (&mut p)
              (&mut state)
              (http.HttpMethod (byte_buf.from-string "GET"))
              (& u-a)
              (http.clone-http-headers (& h-a))
              (http.HttpRequestBodyNone)
              ul
              (trailer_policy.trailer-policy-empty)
              src
              (& cap-zero)
              (caps))
              [(PoolSourceResponseOk r _)
                (pool.pool-response-abandon! (&mut p) r)
                (io.panic "10a6 None+TrivialZero must reject")]
              [(PoolSourceResponseErr
                  (PoolExchangeRejected (HttpExchangeInvalidSource) _)
                  report)
                (expect (= report.counts.closes 1) "10a6 closed")]
              [(PoolSourceResponseErr _ _)
                (io.panic "10a6 expected HttpExchangeInvalidSource")])]))
      ;; HttpBodyOneShot descriptor mismatch -> rejected before I/O.
      (let
        [wrong-desc
          (source.HttpBodyDescriptor
            (source.HttpBodyExact 3)
            (source.default-source-limits)
            (http.HttpHeaderPublic))]
        [cap-wrong : (source.HttpBodyCapability wrong-desc)
          (source.body-one-shot wrong-desc)]
        (match (source.body-bytes
          (byte_buf.as-bytes (& payload))
          (source.default-source-limits)
          (http.HttpHeaderPublic))
          [(HttpBodySourceRejected _ _) (io.panic "10a7 oneshot src")]
          [(HttpBodySourceReady src)
            (match (pool.pool-request-source!
              (&mut p)
              (&mut state)
              (http.HttpMethod (byte_buf.from-string "POST"))
              (& u-a)
              (http.clone-http-headers (& h-a))
              (http.HttpRequestBodyFixed 7)
              ul
              (trailer_policy.trailer-policy-empty)
              src
              (& cap-wrong)
              (caps))
              [(PoolSourceResponseOk r _)
                (pool.pool-response-abandon! (&mut p) r)
                (io.panic "10a7 mismatched OneShot must reject")]
              [(PoolSourceResponseErr
                  (PoolExchangeRejected (HttpExchangeInvalidSource) _)
                  report)
                (expect (= report.counts.closes 1) "10a7 closed")]
              [(PoolSourceResponseErr _ _)
                (io.panic "10a7 expected HttpExchangeInvalidSource")])]))
      ;; HttpBodyReplay capability paired with independent (non-factory) source -> rejected before I/O.
      (match (source.body-bytes-factory
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic)
        2)
        [(HttpBodyFactoryRejected _ _) (io.panic "10a8 factory")]
        [(HttpBodyFactoryReady factory cap-replay)
          (match (source.body-bytes
            (byte_buf.as-bytes (& payload))
            (source.default-source-limits)
            (http.HttpHeaderPublic))
            [(HttpBodySourceRejected _ _) (io.panic "10a8 indep src")]
            [(HttpBodySourceReady indep-src)
              (match (pool.pool-request-source!
                (&mut p)
                (&mut state)
                (http.HttpMethod (byte_buf.from-string "POST"))
                (& u-a)
                (http.clone-http-headers (& h-a))
                (http.HttpRequestBodyFixed 7)
                ul
                (trailer_policy.trailer-policy-empty)
                indep-src
                (& cap-replay)
                (caps))
                [(PoolSourceResponseOk r _)
                  (pool.pool-response-abandon! (&mut p) r)
                  (io.panic "10a8 indep source + HttpBodyReplay must reject")]
                [(PoolSourceResponseErr
                    (PoolExchangeRejected (HttpExchangeInvalidSource) _)
                    report)
                  (expect (= report.counts.closes 1) "10a8 closed")]
                [(PoolSourceResponseErr _ _)
                  (io.panic "10a8 expected HttpExchangeInvalidSource")])])
          ;; Also verify factory + matching capability + mismatched intent rejects before create/I/O.
          (match (pool.pool-request-factory!
            (&mut p)
            (&mut state)
            (http.HttpMethod (byte_buf.from-string "POST"))
            (& u-a)
            (http.clone-http-headers (& h-a))
            (http.HttpRequestBodyFixed 3)
            ul
            (trailer_policy.trailer-policy-empty)
            factory
            (& cap-replay)
            (caps))
            [(PoolFactoryResponseOk r _ _)
              (pool.pool-response-abandon! (&mut p) r)
              (io.panic "10a9 factory intent mismatch must reject")]
            [(PoolFactoryResponseErr
              (PoolExchangeRejected (HttpExchangeInvalidSource) _)
              f-out
              _)
              (expect
                (= (source.body-factory-creates (& f-out)) 0)
                "10a9 0 creates")
              (let
                [_closed (source.body-factory-close f-out)]
                unit)]
            [(PoolFactoryResponseErr _ f-out _)
              (let
                [_closed (source.body-factory-close f-out)]
                (io.panic "10a9 expected HttpExchangeInvalidSource"))])])
      ;; None of the rejected calls touched the idle socket or opened any new socket!
      (expect (= total-creates before-creates) "10a zero sockets dialed")
      (expect (= (pool.pool-stats (& p)).idle 1) "10a warm idle untouched")
      (expect
        (= (pool.pool-stats (& p)).stale-retries before-retries)
        "10a 0 stale retries")
      ;; Verify exact HttpBodyNoBody + HttpBodyNone + HttpRequestBodyNone pair DOES retry cleanly.
      (let
        [none-desc
          (source.HttpBodyDescriptor
            (source.HttpBodyNone)
            (source.default-source-limits)
            (http.HttpHeaderPublic))]
        (match (source.body-empty none-desc)
          [(HttpBodySourceRejected _ _) (io.panic "10a10 none src")]
          [(HttpBodySourceReady src)
            (match (pool.pool-request-source!
              (&mut p)
              (&mut state)
              (http.HttpMethod (byte_buf.from-string "GET"))
              (& u-a)
              (http.clone-http-headers (& h-a))
              (http.HttpRequestBodyNone)
              ul
              (trailer_policy.trailer-policy-empty)
              src
              (& cap-none)
              (caps))
              [(PoolSourceResponseErr _ _)
                (io.panic "10a10 exact NoBody stale retry failed")]
              [(PoolSourceResponseOk resp _)
                (expect
                  (pool.pooled-response-retried? (& resp))
                  "10a10 retried")
                (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
                  [(PoolCollectErr _) (io.panic "10a10 collect")]
                  [(PoolCollected c)
                    (expect (= c.head.status.code 200) "10a10 200")])])]))
      (pool.pool-clear-idle! (&mut p)))
    ;; 10b. pool-response-collect! with max-bytes = i64::MAX succeeds without overflow.
    (set! default-rx "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr _) (io.panic "10b req failed")]
      [(PoolResponseOk resp)
        (match (pool.pool-response-collect!
          (&mut p)
          resp
          9223372036854775807
          (caps))
          [(PoolCollectErr _) (io.panic "10b collect i64::MAX failed")]
          [(PoolCollected c)
            (expect (= c.head.status.code 200) "10b 200")
            (expect (= c.body.len 2) "10b body len=2")
            (expect c.returned-to-pool? "10b pooled")])])
    ;; 10c. Warm-pool checkout with already-expired HttpOverallAbsoluteMs returns TimedOut.
    (expect (= (pool.pool-stats (& p)).idle 1) "10c pool warm before checkout")
    (let
      [before-reuses (pool.pool-stats (& p)).reuses]
      [expired-deadlines
        (connector.HttpPhaseDeadlines
          5000
          5000
          5000
          5000
          5000
          5000
          (connector.HttpOverallAbsoluteMs (- tick 1)))]
      [expired-cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.V6ThenV4)
          expired-deadlines
          8
          64
          1024
          1024)]
      (match (pool.pool-checkout-origin-with-config!
        (&mut p)
        (&mut state)
        (& o-a)
        expired-cfg
        (caps))
        [(HttpPoolLeased lease)
          (pool.close-pool-lease lease)
          (io.panic "10c expired warm checkout must return TimedOut")]
        [(HttpPoolCheckoutErr (PoolTransportError err))
          (expect (= err.phase (connector.HttpPhaseDns)) "10c phase")
          (expect (= err.kind (connector.TimedOut)) "10c TimedOut")
          (expect
            (= err.disposition (connector.HttpDispositionNotOpened))
            "10c not opened")
          (expect (string.eq err.origin "http://a.test:80") "10c origin")]
        [(HttpPoolCheckoutErr _) (io.panic "10c expected PoolTransportError")])
      (expect (= (pool.pool-stats (& p)).idle 1) "10c warm idle preserved")
      (expect (= (pool.pool-stats (& p)).reuses before-reuses) "10c 0 reuses"))
    (let
      [s (pool.pool-close! p)]
      (expect (= s.closes s.connects) "10a-c closes == connects")))
  ;; 10d. Steady chunked framing/trailer trickle (20B every 30ms, spanning > 100ms)
  ;;      under response-body-idle-ms=50, response-body-overall-ms=5000 succeeds
  ;;      without TimedOut or WorkExhausted; a true idle stall > 50ms still times out.
  (let
    [state (make-resolver)]
    [base (pool.default-pool-config)]
    [trickle-deadlines
      (connector.HttpPhaseDeadlines
        500
        500
        500
        500
        50
        5000
        (connector.HttpNoOverallDeadline))]
    [trickle-conn
      (connector.HttpConnectorConfig
        (connector.HttpPlainTcp)
        (policy.V6ThenV4)
        trickle-deadlines
        8
        64
        1024
        2)]
    [p
      (make-pool-ok
        (pool.HttpPoolConfig
          8
          4
          4
          2
          60000
          300000
          100
          trickle-conn
          base.exchange))]
    [u-a (parse-url "http://a.test/trickle")]
    [h-a (host-headers "a.test")]
    [chunked-full : String
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2;ext=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\nhi\r\n0;fin=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\r\n\r\n"]
    [chunked-stall : String
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2;ext=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
    ;; 10d1. Advance-driven trickle (20B every 30ms across >100ms total) succeeds!
    (set! default-rx (string.copy chunked-full))
    (set! next-create-read-mode 8)
    (let
      [t0 tick]
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "10d1 head failed")]
        [(PoolResponseOk resp)
          (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
            [(PoolCollectErr _) (io.panic "10d1 steady trickle must succeed")]
            [(PoolCollected c)
              (expect (= c.head.status.code 200) "10d1 200")
              (expect (= c.body.len 2) "10d1 body len=2")
              (expect (> (- tick t0) 100) "10d1 spanned > 100ms")
              (expect c.returned-to-pool? "10d1 pooled")])]))
    (pool.pool-clear-idle! (&mut p))
    ;; 10d2. Interleaved WouldBlock + 20B progress under io-work=2 resets stalls & succeeds!
    (set! default-rx (string.copy chunked-full))
    (set! next-create-read-mode 9)
    (let
      [t0 tick]
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-a)
        (http.clone-http-headers (& h-a))
        (trailer_policy.trailer-policy-empty)
        (caps))
        [(PoolResponseErr _) (io.panic "10d2 head failed")]
        [(PoolResponseOk resp)
          (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
            [(PoolCollectErr _)
              (io.panic "10d2 interleaved trickle must succeed")]
            [(PoolCollected c)
              (expect (= c.head.status.code 200) "10d2 200")
              (expect (= c.body.len 2) "10d2 body len=2")
              (expect (> (- tick t0) 100) "10d2 spanned > 100ms")
              (expect c.returned-to-pool? "10d2 pooled")])]))
    (pool.pool-clear-idle! (&mut p))
    ;; 10d3. True idle stall > 50ms after initial progress still returns TimedOut!
    (set! default-rx (string.copy chunked-stall))
    (set! next-create-read-mode 8)
    (match (pool.pool-request!
      (&mut p)
      (&mut state)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (& u-a)
      (http.clone-http-headers (& h-a))
      (trailer_policy.trailer-policy-empty)
      (caps))
      [(PoolResponseErr _) (io.panic "10d3 head failed")]
      [(PoolResponseOk resp)
        (match (pool.pool-response-collect! (&mut p) resp 1024 (caps))
          [(PoolCollectErr (PoolTransportError err))
            (expect
              (= err.phase (connector.HttpPhaseResponseBody))
              "10d3 phase")
            (expect (= err.kind (connector.TimedOut)) "10d3 TimedOut")]
          [_ (io.panic "10d3 true idle stall must time out")])])
    (let
      [s (pool.pool-close! p)]
      (expect (= s.active 0) "10d active=0")
      (expect (= s.idle 0) "10d idle=0")
      (expect (= s.closes s.connects) "10d closes == connects")
      (expect (= open-count 0) "10d no leaks"))))

(define (main) : i64
  (test-config-validation)
  (test-keying-and-isolation)
  (test-caps-and-evictions)
  (test-idle-peek-probe)
  (test-stale-retry-matrix)
  (test-reusability-gate)
  (test-phase-timeouts-and-cancellations)
  (test-plans-proxy-and-https)
  (test-two-client-isolation-and-cleanup)
  (test-review-regressions)
  42)