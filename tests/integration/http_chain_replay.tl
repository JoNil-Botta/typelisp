(import stdlib.byte_buf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_decode as decode)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_head_codec as codec)
(import stdlib.net.http_origin_auth as auth)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_redirect_chain as chain)
(import stdlib.net.http_trailer_policy as trailers)
(import stdlib.net.http_types as http)
(import stdlib.net.url)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)

(defenum Case
  (Fixed)
  (Chunked)
  (EarlyReplay)
  (EarlyOneShot)
  (EarlyOneShotAuth)
  (Rewrite)
  (WrongToken)
  (WrongDescriptor)
  (CancelSensitive)
  (WrongTarget)
  (FailedRedirectOpen)
  (CreateLimit)
  (ExpiredCreate)
  (ExpiredEof)
  (Fuel)
  (ZeroRedirect)
  (Zero))

(define scenario : Case
  (Fixed))
(define opened : i64
  0)
(define closed : i64
  0)
(define providers : i64
  0)
(define written : i64
  0)
(define read-at : i64
  0)
(define sensitive-writes : i64
  0)
(define produces : i64
  0)
(define create-calls : i64
  0)
(define source-closes : i64
  0)
(define factory-closes : i64
  0)
(define source-at : i64
  0)

; Not `clock`: that name would capture `stdlib/x509_path.tl`'s `clock`
; import alias (#11194).
(define fake-clock : i64
  0)

(define (checked-url [text : String]) : url.HttpUrl
  (match (url.parse-http-url (& text) (url.default-url-limits))
    [(HttpUrlOk value) value]
    [_ (io.panic "invalid fixture URL")]))

(define (fixed-zero?) : bool
  (or (= scenario (Zero)) (= scenario (ZeroRedirect))))

(define (target [hop : i64]) : String
  (if (or (= hop 0) (= scenario (Zero)))
    "/start"
    "/next?q=fixture"))

(define (authenticated? [hop : i64]) : bool
  (or (= hop 2) (and (= scenario (Zero)) (= hop 1))))

(define (rewritten? [hop : i64]) : bool
  (and (= scenario (Rewrite)) (> hop 0)))

(define (early? [hop : i64]) : bool
  (and
    (= hop 0)
    (match scenario
      [(or (EarlyReplay) (EarlyOneShot) (EarlyOneShotAuth) (Rewrite)) true]
      [_ false])))

(define (wire-head [hop : i64]) : String
  (str_cat.str-cat
    (if (rewritten? hop)
      "GET "
      "POST ")
    (target hop)
    " HTTP/1.1\r\nHost: unit.test\r\n"
    (cond
      [(rewritten? hop) ""]
      [(= scenario (Chunked))
        "Transfer-Encoding: chunked\r\nTrailer: x-first, x-second\r\n"]
      [(fixed-zero?) "Content-Length: 0\r\n"]
      [else "Content-Length: 3\r\n"])
    (if (authenticated? hop)
      "Authorization: Basic Zml4dHVyZQ==\r\n"
      "")
    "\r\n"))

(define (wire-body [hop : i64]) : String
  (cond
    [(or (early? hop) (rewritten? hop) (fixed-zero?)) ""]
    [(= scenario (Chunked))
      "3\r\nabc\r\n0\r\nx-second: two\r\nx-first: one\r\n\r\n"]
    [else "abc"]))

(define (reply [hop : i64]) : String
  (cond
    [(authenticated? hop) "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"]
    [(or (> hop 0) (= scenario (Zero)) (= scenario (EarlyOneShotAuth)))
      "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"fixture\"\r\nContent-Length: 3\r\n\r\nold"]
    [(= scenario (Rewrite))
      "HTTP/1.1 303 See Other\r\nLocation: /next?q=fixture\r\nContent-Length: 3\r\n\r\nold"]
    [else
      "HTTP/1.1 307 Temporary Redirect\r\nLocation: /next?q=fixture\r\nContent-Length: 3\r\n\r\nold"]))

;; For the EOF deadline case, the response becomes readable only after EOF.
(define (read-wire [hop : i64] [output : (&mut bytes)]) : exchange.HttpExchangeIo
  (when
    (and (= scenario (ExpiredEof)) (< fake-clock 10))
    (return (exchange.HttpExchangeWouldBlock)))
  (let
    [length (+ (string-length (wire-head hop)) (string-length (wire-body hop)))]
    (when (< written length) (return (exchange.HttpExchangeWouldBlock)))
    (test.assert-i64-eq
      written
      length
      "the expected attempt bytes were accepted before its response")
    (let
      [text (reply hop)]
      [data (byte_buf.str-as-bytes (& text))]
      [size
        (math.i64-min
          (- (byte_buf.bytes-length data) read-at)
          (byte_buf.bytes-length output))]
      (when (= size 0) (return (exchange.HttpExchangeWouldBlock)))
      (for [i (iterator.range 0 size)]
        (byte_buf.bytes-set! output i (byte_buf.bytes-ref data (+ read-at i))))
      (+= read-at size)
      (exchange.HttpExchangeProgress size))))

(define (write-wire [hop : i64] [data : (& bytes)]) : exchange.HttpExchangeIo
  (let
    [head (wire-head hop)]
    [text (str_cat.str-cat (string.copy head) (wire-body hop))]
    [expected (byte_buf.str-as-bytes (& text))]
    [size (math.i64-min 3 (byte_buf.bytes-length data))]
    (when
      (authenticated? hop)
      (test.assert-true
        (>= written (string-length head))
        "authenticated head uses only the sensitive writer"))
    (test.assert-true
      (<= (+ written size) (byte_buf.bytes-length expected))
      "no excess request bytes")
    (for [i (iterator.range 0 size)]
      (test.assert-true
        (=
          (byte_buf.bytes-ref data i)
          (byte_buf.bytes-ref expected (+ written i)))
        "payload, framing and ordered trailers match"))
    (+= written size)
    (exchange.HttpExchangeProgress size)))

(define (sensitive-sink [hop : i64] [pointer : (Ptr u8)] [offered : i64]) : exchange.HttpExchangeIo
  (let
    [head (wire-head hop)]
    [expected (byte_buf.str-as-bytes (& head))]
    [size (math.i64-min offered 5)]
    (test.assert-true
      (authenticated? hop)
      "write belongs to approved auth attempt")
    (test.assert-true
      (<= (+ written offered) (byte_buf.bytes-length expected))
      "offer ends at head boundary")
    (for [i (iterator.range 0 size)]
      (test.assert-true
        (=
          (unsafe
            (ptr-read (ptr-offset pointer i)))
          (byte_buf.bytes-ref expected (+ written i)))
        "exact sensitive request head"))
    (+= sensitive-writes 1)
    (+= written size)
    (exchange.HttpExchangeProgress size)))

(define (write-sensitive
  [hop : i64]
  [offer : (& offer (wire.SensitiveOffer frame))]
  [offset : i64]
  [_count : i64]) : exchange.HttpExchangeIo
  (test.assert-i64-eq
    offset
    written
    "sensitive short writes advance only by accepted bytes")
  (unsafe
    (wire.emit-offer offer hop sensitive-sink)))

(define (close-wire [hop : i64]) : unit
  (test.assert-i64-eq hop closed "every connection closes once")
  (when
    (and (= scenario (WrongTarget)) (= hop 2))
    (test.assert-i64-eq written 0 "wrong destination receives no head or body"))
  (+= closed 1))

(define (open-wire [origin : (& r url.HttpOrigin)] [path : (& r bytes)]) : wire.OpenResult
  (let
    [hop opened]
    [key (url.http-origin-key origin)]
    [target-text (byte_buf.bytes-to-string path)]
    (test.assert-i64-eq
      closed
      opened
      "intermediate response closed before open")
    (test.assert-true
      (string.eq key "https://unit.test:443")
      "canonical origin")
    (test.assert-true (string.eq target-text (target hop)) "exact open target")
    (when
      (rewritten? hop)
      (test.assert-i64-eq
        factory-closes
        1
        "rewrite retires the recipe before the next open"))
    (when
      (and (= scenario (FailedRedirectOpen)) (= hop 1))
      (return (wire.OpenFailed)))
    (+= opened 1)
    (set! read-at 0)
    (set! written 0)
    (wire.Opened
      (wire.bind-transport
        (if (and (= scenario (WrongTarget)) (= hop 2))
          "https://unit.test:443/next?q=wrong"
          (str_cat.str-cat key target-text))
        hop
        read-wire
        write-wire
        close-wire
        (decode.HttpBodyPlainTransport)
        write-sensitive))))

(define (control [_interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
  (if (and (= scenario (CancelSensitive)) (> sensitive-writes 0))
    (exchange.HttpExchangeCancel)
    (exchange.HttpExchangeContinue)))

(define (now-ms) : i64
  fake-clock)

(define (provide [request : (& request (auth.ProviderRequest r c))]) : auth.ProviderResult
  (+= providers 1)
  (test.assert-i64-eq closed opened "401 closes before invoking provider")
  (test.assert-i64-eq
    request.attempt
    1
    "redirects do not count as credential attempts")
  (test.assert-true
    (string.eq (byte_buf.bytes-to-string request.target) (target (- opened 1)))
    "provider target comes from challenged request")
  (test.assert-true
    (string.eq
      (byte_buf.bytes-to-string request.method)
      (if (= scenario (Rewrite))
        "GET"
        "POST"))
    "provider method comes from challenged request")
  (test.assert-true
    (match request.replay
      [(HttpRedirectBodyReplay _)
        (and (not (fixed-zero?)) (!= scenario (Rewrite)))]
      [(HttpRedirectBodyEmptyFixed) (fixed-zero?)]
      [(HttpRedirectBodyDrop) (= scenario (Rewrite))]
      [_ false])
    "provider receives exact replay action")
  (let
    [text : String "Basic Zml4dHVyZQ=="]
    [origin (checked-url "https://unit.test")]
    (match (secret.bytes-from-bytes
      (byte_buf.str-as-bytes (& text))
      (string-length text))
      [(SecretBytesOk owner)
        (auth.Supply
          (wire.credential
            (url.http-url-origin (& origin))
            0
            true
            (byte_buf.from-string "fixture")
            owner))]
      [_ (io.panic "could not allocate fixture credential")])))

(define (fill-source [context : i64] [output : (&mut bytes)]) : source.HttpBodyProducerFill
  (test.assert-i64-eq context (+ source-closes 1) "fresh live attempt")
  (when
    (= source-at 3)
    (when (= scenario (ExpiredEof)) (set! fake-clock 10))
    (return (source.HttpBodyEndReady)))
  (+= produces 1)
  (let
    [size (math.i64-min (- 3 source-at) (byte_buf.bytes-length output))]
    (for [i (iterator.range 0 size)]
      (byte_buf.bytes-set! output i (cast (+ 97 source-at i) : u8)))
    (+= source-at size)
    (source.HttpBodyProduced size)))

(define (finish-source [_context : i64]) : source.HttpBodyProducerFinish
  (test.assert-true
    (!= scenario (ExpiredEof))
    "deadline at EOF skips finalize callback")
  (let
    [fields (http.headers-empty)]
    (when
      (= scenario (Chunked))
      (http.headers-push!
        (&mut fields)
        (redirect.redirect-generated-field "x-second" "two"))
      (http.headers-push!
        (&mut fields)
        (redirect.redirect-generated-field "x-first" "one")))
    (source.HttpBodyProducerTrailers fields)))

(define (close-source [context : i64]) : u16
  (+= source-closes 1)
  (test.assert-i64-eq context source-closes "attempt closes exactly once")
  (if (or
    (and
      (or (= scenario (CancelSensitive)) (= scenario (WrongTarget)))
      (= context 3))
    (and (= scenario (FailedRedirectOpen)) (= context 2)))
    (cast 9 : u16)
    (cast 0 : u16)))

(define (close-factory [_context : i64]) : u16
  (+= factory-closes 1)
  (test.assert-i64-eq factory-closes 1 "recipe closes exactly once")
  (cast 0 : u16))

(define (close-other-factory [_context : i64]) : u16
  (cast 0 : u16))

(define (make-source
  [context : i64]
  [descriptor : (source.HttpBodyDescriptor input)]) : (source.HttpBodySourceNew
    input)
  (unsafe
    (source.body-custom
      descriptor
      context
      fill-source
      finish-source
      close-source)))

(define (create-source
  [_context : i64]
  [descriptor : (source.HttpBodyDescriptor input)]) : (source.HttpBodySourceNew
    input)
  (test.assert-i64-eq
    source-closes
    create-calls
    "previous attempt retired before next creation")
  (test.assert-i64-eq
    closed
    opened
    "intermediate connection closed before next creation")
  (+= create-calls 1)
  (set! source-at 0)
  (when
    (and (= scenario (ExpiredCreate)) (= create-calls 2))
    (set! fake-clock 10))
  (when
    (= scenario (WrongDescriptor))
    (set! descriptor.limits.max-fill-bytes 1))
  (make-source create-calls descriptor))

(define (fixture-request) : redirect.HttpRedirectRequest
  (let
    [fields (http.headers-empty)]
    [method (http.HttpMethod (byte_buf.from-string "POST"))]
    [provenance
      (redirect.HttpRedirectProvenance (HttpRedirectGenerated) false false)]
    [sources (array provenance provenance provenance)]
    (http.headers-push!
      (&mut fields)
      (redirect.redirect-generated-field "Host" "unit.test"))
    (when
      (= scenario (Chunked))
      (http.headers-push!
        (&mut fields)
        (redirect.redirect-generated-field "Trailer" "X-First, X-Second")))
    (when
      (fixed-zero?)
      (http.headers-push!
        (&mut fields)
        (redirect.redirect-generated-field "Content-Length" "0"))
      (http.headers-push!
        (&mut fields)
        (redirect.redirect-generated-field "Content-Length" "0")))
    (match (codec.serialize-request-head
      (http.HttpMethod (byte_buf.from-string "POST"))
      (http.HttpRequestTarget (byte_buf.from-string "/start"))
      (http.clone-http-headers (& fields))
      (match scenario
        [(Chunked) (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))]
        [(or (Zero) (ZeroRedirect)) (http.HttpRequestBodyFixed 0)]
        [_ (http.HttpRequestBodyFixed 3)])
      (http.default-head-limits))
      [(HttpRequestSerializeOk checked)
        (let
          [count (http.headers-len (& fields))]
          (match (redirect.redirect-request
            (checked-url "https://unit.test/start")
            method
            checked.body-plan
            fields
            (slice-view (& sources) 0 count))
            [(HttpRedirectRequestOk request) request]
            [_ (io.panic "invalid fixture provenance")]))]
      [_ (io.panic "invalid fixture request head")])))

(define (allow-trailer [rules : trailers.HttpTrailerPolicy] [name : String]) : trailers.HttpTrailerPolicy
  (match (trailers.trailer-policy-add
    rules
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderPublic)
    (trailers.HttpTrailerAtMostOnce))
    [(HttpTrailerPolicyAddOk result) result]
    [_ (io.panic "invalid fixture trailer rule")]))

(define (drive
  [request : redirect.HttpRedirectRequest]
  [owner : (chain.ChainBodyInput input)]) : chain.ChainStep
  (let
    [policy (redirect.default-redirect-policy)]
    [limits (auth.default-driver-limits)]
    (set! policy.unsafe-mode (HttpRedirectAllowUnsafeMethods))
    (when (= scenario (Fuel)) (set! limits.operations 1))
    ;; Canonical framing leaves space for Authorization even with a full input list.
    (when (fixed-zero?) (set! limits.exchange.head.max-fields 3))
    (chain.start-owned
      request
      owner
      policy
      limits
      (encode.default-request-body-limits)
      (allow-trailer
        (allow-trailer (trailers.trailer-policy-empty) "x-first")
        "x-second")
      (chain.ChainDeadline 10 now-ms)
      (auth.AuthCallbacks provide open-wire control))))

(define (reset-fixture [mode : Case]) : unit
  (set! scenario mode)
  (set! opened 0)
  (set! closed 0)
  (set! providers 0)
  (set! written 0)
  (set! read-at 0)
  (set! sensitive-writes 0)
  (set! produces 0)
  (set! create-calls 0)
  (set! source-closes 0)
  (set! factory-closes 0)
  (set! source-at 0)
  (set! fake-clock 0))

(define (exercise [mode : Case]) : chain.ChainStep
  (reset-fixture mode)
  (let
    [request (fixture-request)]
    [plan (http.clone-http-request-body-plan (& request.body-plan))]
    [limits (source.default-source-limits)]
    [public (http.HttpHeaderPublic)]
    [descriptor (source.body-descriptor (& plan) limits public)]
    (match mode
      [(or (Zero) (ZeroRedirect))
        (let
          [payload : String ""]
          (match (source.body-bytes-factory
            (byte_buf.str-as-bytes (& payload))
            limits
            public
            1)
            [(HttpBodyFactoryReady factory capability)
              (drive request (chain.ChainFactory factory capability))]
            [_ (io.panic "zero factory rejected")]))]
      [(or (EarlyOneShot) (EarlyOneShotAuth))
        (match (make-source 1 descriptor)
          [(HttpBodySourceReady attempt)
            (drive request (chain.ChainOneShot attempt))]
          [_ (io.panic "one-shot fixture rejected")])]
      [_
        (match (unsafe
          (source.body-custom-factory
            descriptor
            0
            create-source
            close-factory
            (if (= mode (CreateLimit))
              1
              4)))
          [(HttpBodyFactoryReady factory capability)
            (if (= mode (WrongToken))
              (match (unsafe
                (source.body-custom-factory
                  descriptor
                  0
                  create-source
                  close-other-factory
                  3))
                [(HttpBodyFactoryReady other wrong)
                  (let
                    [_closed (source.body-factory-close other)]
                    (drive request (chain.ChainFactory factory wrong)))]
                [_ (io.panic "other factory fixture")])
              (drive request (chain.ChainFactory factory capability)))]
          [_ (io.panic "custom factory rejected")])])))

(define (assert-progress
  [progress : (& chain.ChainProgress)]
  [hops : i64]
  [attempts : i64]
  [creates : i64]) : unit
  (test.assert-i64-eq
    (redirect.redirect-count (& progress.history))
    hops
    "redirect count")
  (test.assert-i64-eq progress.auth-attempts attempts "auth attempt count")
  (test.assert-i64-eq progress.factory-attempts creates "factory attempt count"))

(define (succeeds
  [mode : Case]
  [hops : i64]
  [creates : i64]
  [connections : i64]
  [fills : i64]) : unit
  (match (exercise mode)
    [(ChainResponse progress body)
      (test.assert-i64-eq
        (exchange.exchange-response-head (& body)).status.code
        200
        "final response")
      (assert-progress (& progress) hops 1 creates)
      (test.assert-true
        (match (& progress.factory-close)
          [(FactoryClosed (HttpBodyClosed)) true]
          [_ false])
        "factory retirement remains visible after a successful chain")
      (test.assert-i64-eq
        closed
        (- connections 1)
        "final unread response stays owned")
      (exchange.exchange-abandon-body body)]
    [(ChainStopped progress (ChainDriverStopped reason))
      (io.panic (auth.failure-event progress.auth-attempts reason))]
    [_ (io.panic "expected owned replay success")])
  (test.assert-i64-eq opened connections "expected fresh connections")
  (test.assert-i64-eq closed connections "all connections closed")
  (test.assert-i64-eq providers 1 "one provider call")
  (test.assert-true
    (> sensitive-writes 1)
    "sensitive head was sent in short writes")
  (test.assert-i64-eq produces fills "fresh attempts produce only when needed")
  (unless
    (fixed-zero?)
    (test.assert-i64-eq
      create-calls
      creates
      "one factory create per approved attempt")
    (test.assert-i64-eq source-closes creates "all created sources retired")
    (test.assert-i64-eq factory-closes 1 "recipe retired")))

(defenum Rejection
  (ReplayRedirect)
  (ReplayAuth)
  (Token)
  (Descriptor)
  (CancelledDuringSend)
  (Destination)
  (OpenRefused)
  (FactoryBudget)
  (Deadline)
  (OperationBudget))

(define (rejects
  [mode : Case]
  [why : Rejection]
  [connections : i64]
  [hops : i64]
  [attempts : i64]
  [creates : i64]
  [retired : i64]) : unit
  (match (exercise mode)
    [(ChainStopped progress failure)
      (assert-progress (& progress) hops attempts creates)
      (test.assert-true
        (match failure
          [(ChainRedirectRejected (HttpRedirectReplayRequired))
            (= why (ReplayRedirect))]
          [(ChainDriverStopped (BodyReplayRequired)) (= why (ReplayAuth))]
          [(ChainFactoryFailed (HttpBodyFactoryWrongToken)) (= why (Token))]
          [(ChainFactoryFailed
              (HttpBodyFactorySourceMismatch (HttpBodyClosed) (HttpBodyClosed)))
            (= why (Descriptor))]
          [(ChainDriverStopped (Cancelled)) (= why (CancelledDuringSend))]
          [(ChainDriverStopped (TargetMismatch)) (= why (Destination))]
          [(ChainDriverStopped (TransportFailure)) (= why (OpenRefused))]
          [(ChainFactoryFailed (HttpBodyFactoryCreateLimit))
            (= why (FactoryBudget))]
          [(ChainDriverStopped (Expired)) (= why (Deadline))]
          [(ChainDriverStopped (BudgetExhausted)) (= why (OperationBudget))]
          [_ false])
        "typed replay refusal")
      (when
        (or
          (= mode (EarlyOneShot))
          (= mode (EarlyOneShotAuth))
          (= mode (CancelSensitive))
          (= mode (WrongTarget))
          (= mode (FailedRedirectOpen))
          (= mode (ExpiredEof)))
        (match (& progress.last-source)
          [(SourceReport report)
            (test.assert-i64-eq
              report.counts.produced
              (if (= mode (ExpiredEof))
                3
                0)
              "report retains the bytes produced before refusal")
            (test.assert-i64-eq
              report.counts.finalizes
              0
              "attempt skips producer finalize")
            (test.assert-i64-eq
              report.counts.closes
              1
              "attempt closes the source")
            (when
              (or
                (= mode (CancelSensitive))
                (= mode (WrongTarget))
                (= mode (FailedRedirectOpen)))
              (test.assert-i64-eq
                report.counts.fills
                0
                "fresh source was never polled")
              (test.assert-true
                (match (& report.close)
                  [(HttpBodyCloseError code) (= code (cast 9 : u16))]
                  [_ false])
                "refused send preserves the source close result"))]
          [_ (io.panic "expected source report")]))]
    [_ (io.panic "expected owned replay refusal")])
  (test.assert-i64-eq
    opened
    connections
    "failed attempts do not open extra connections")
  (test.assert-i64-eq closed connections "all connections retired on refusal")
  (test.assert-i64-eq
    providers
    (if (or (= mode (WrongTarget)) (= mode (CancelSensitive)))
      1
      0)
    "exact provider calls on refusal")
  (test.assert-i64-eq
    sensitive-writes
    (if (= mode (CancelSensitive))
      1
      0)
    "refusal permits no further sensitive writes")
  (test.assert-i64-eq create-calls creates "exact create calls on refusal")
  (test.assert-i64-eq source-closes retired "exact source cleanup on refusal")
  (test.assert-i64-eq
    factory-closes
    (if (or (= mode (EarlyOneShot)) (= mode (EarlyOneShotAuth)))
      0
      1)
    "recipe cleanup on refusal"))

(define (binding-factory [descriptor : (source.HttpBodyDescriptor input)]) : (source.HttpBodyFactory
    input)
  (match (unsafe
    (source.body-custom-factory
      descriptor
      0
      create-source
      close-other-factory
      1))
    [(HttpBodyFactoryReady factory _) factory]
    [_ (io.panic "fixture factory rejected")]))

(define (check-factory-binding) : unit
  (reset-fixture (EarlyOneShotAuth))
  (let
    [request (fixture-request)]
    [mode
      (exchange.ExchangeUpload
        (redirect.body-intent (& request.body-plan))
        (encode.default-request-body-limits))]
    [limits (auth.default-driver-limits)]
    [callbacks (auth.AuthCallbacks provide open-wire control)]
    [session
      (match (auth.new-session limits)
        [(SessionReady session) session]
        [_ (io.panic "fixture session rejected")])]
    [descriptor
      (source.body-descriptor
        (& request.body-plan)
        (source.default-source-limits)
        (http.HttpHeaderPublic))]
    [first (binding-factory descriptor)]
    [replacement (binding-factory descriptor)]
    [token (source.body-factory-token (& first))]
    [other (source.body-factory-token (& replacement))]
    [action (redirect.HttpRedirectBodyReplay token)]
    [other-action (redirect.HttpRedirectBodyReplay other)]
    [path : String "/start"]
    [prepared
      (match (exchange.prepare-url-request
        (http.HttpMethod (byte_buf.from-string "POST"))
        (& request.url)
        (http.clone-http-headers
          (redirect.redirect-request-headers (& request)))
        limits.exchange
        (trailers.trailer-policy-empty)
        mode)
        [(HttpPrepared prepared) prepared]
        [_ (io.panic "fixture request rejected")])]
    (match (source.body-factory-create
      first
      token
      (source.body-cancellation false))
      [(HttpBodyCreated retained attempt)
        (let
          [_closed (source.body-factory-close retained)]
          [response
            (match (auth.send-public-source
              (&mut session)
              (open-wire
                (& (url.http-url-origin (& request.url)))
                (byte_buf.str-as-bytes (& path)))
              prepared
              attempt
              (& callbacks))
              [(SourceResponse response _) response]
              [_ (io.panic "fixture request failed")])]
          (test.assert-true
            (match (wire.approved-head
              (& request)
              (& response)
              (& other-action)
              limits.parser
              limits.exchange
              mode)
              [(UnapprovedTarget) true]
              [_ false])
            "401 evidence is bound to the factory that made the sent source")
          (match (auth.authorize
            (&mut session)
            (& request)
            (& action)
            mode
            response
            (& callbacks))
            [(AuthRetry frame)
              (match (source.body-factory-create
                replacement
                other
                (source.body-cancellation false))
                [(HttpBodyCreated retained attempt)
                  (let
                    [_closed (source.body-factory-close retained)]
                    (match (auth.send-source-approved
                      (&mut session)
                      (wire.OpenFailed)
                      frame
                      attempt
                      (& callbacks))
                      [(SourceOpenFailed (TargetMismatch) report)
                        (test.assert-i64-eq
                          report.counts.closes
                          1
                          "replacement source retires once")]
                      [_ (io.panic "expected factory provenance refusal")]))]
                [_ (io.panic "replacement fixture source rejected")])]
            [_ (io.panic "matching factory evidence failed")]))]
      [_ (io.panic "initial fixture source rejected")])
    (test.assert-i64-eq opened 1 "replacement never opens a connection")
    (test.assert-i64-eq closed 1 "401 retires the initial connection")
    (test.assert-i64-eq source-closes 2 "both fixture sources retire once")))

(define (main) : i64
  (succeeds (Fixed) 1 3 3 3)
  (succeeds (Chunked) 1 3 3 3)
  (succeeds (EarlyReplay) 1 3 3 2)
  (succeeds (Rewrite) 1 1 3 0)
  (succeeds (Zero) 0 1 2 0)
  (succeeds (ZeroRedirect) 1 1 3 0)
  (rejects (EarlyOneShot) (ReplayRedirect) 1 0 0 0 1)
  (rejects (EarlyOneShotAuth) (ReplayAuth) 1 0 1 0 1)
  (rejects (WrongToken) (Token) 0 0 0 0 0)
  (rejects (WrongDescriptor) (Descriptor) 0 0 0 1 1)
  (rejects (CancelSensitive) (CancelledDuringSend) 3 1 1 3 3)
  (rejects (WrongTarget) (Destination) 3 1 1 3 3)
  (rejects (FailedRedirectOpen) (OpenRefused) 1 0 0 2 2)
  (rejects (CreateLimit) (FactoryBudget) 1 0 0 1 1)
  (rejects (ExpiredCreate) (Deadline) 1 0 0 2 2)
  (rejects (ExpiredEof) (Deadline) 1 0 0 1 1)
  (test.assert-i64-eq fake-clock 10 "EOF callback crosses the shared deadline")
  (rejects (Fuel) (OperationBudget) 0 0 0 1 1)
  (check-factory-binding)
  42)