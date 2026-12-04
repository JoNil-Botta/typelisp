(import stdlib.byte_buf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.net.http_auth as auth)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_origin_auth as origin_auth)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_head_codec as codec)
(import stdlib.net.http_collect as collect)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)
(import stdlib.net.url)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)

(defenum Case
  (Success)
  (Capped)
  (Params)
  (Declines)
  (ProviderError)
  (Malformed)
  (WrongScheme)
  (WrongOrigin)
  (WrongRealm)
  (AbsentRealm)
  (WrongTransport)
  (Repeat)
  (RedirectBudget)
  (Alternating)
  (Limit)
  (SmallValue)
  (BadFrame)
  (CancelBefore)
  (CancelAfterProvider)
  (CancelWrite)
  (TimeoutRead)
  (AdapterCancelRead)
  (AdapterTimeoutRead)
  (AdapterCancelWrite)
  (AdapterTimeoutWrite)
  (OtherRequest)
  (OtherOrigin)
  (OtherMethod)
  (Unbound)
  (UnboundSuccess)
  (Trailer)
  (BadCount)
  (Terminal)
  (NoFuel)
  (Proxy)
  (NextProxy)
  (OneShot)
  (SentFixedBody)
  (SentChunkedBody)
  (SentEmptyFixed)
  (ChangedFraming)
  (BadPlan)
  (TamperedMethod)
  (FullHead)
  (FieldLimit)
  (InvalidBudget)
  (DuplicateParam)
  (BadQuote)
  (TooManyParams)
  (NoSelection)
  (OpenFailure)
  (EmptyBudget))

(define scenario : Case
  (Success))
(define provider-calls : i64
  0)
(define opens : i64
  0)
(define closes : i64
  0)
(define writes : i64
  0)
(define accepted : i64
  0)
(define read-at : i64
  0)
(define source-ptr : (Ptr u8)
  (ptr-null : (Ptr u8)))
(define source-size : i64
  0)
(define frame-ptr : (Ptr u8)
  (ptr-null : (Ptr u8)))
(define frame-size : i64
  0)

(define (checked-url [text : String]) : url.HttpUrl
  (match (url.parse-http-url (& text) (url.default-url-limits))
    [(HttpUrlOk target) target]
    [_ (io.panic "invalid fixture URL")]))

(define (fixture-head [text : String]) : http.HttpResponseHead
  (match (codec.response-parser-feed
    (codec.response-parser-default (HttpResponseToOther) (HttpConnectDenied))
    (byte_buf.str-as-bytes (& text)))
    [(HttpResponseFeedComplete response _) response]
    [_ (io.panic "invalid fixture head")]))

(define (plan) : redirect.HttpRedirectExchange
  (let
    [source (checked-url "https://unit.test/from")]
    [headers
      (http.headers-append
        (http.headers-empty)
        (redirect.redirect-generated-field "Host" "unit.test"))]
    [sources
      (array
        (redirect.HttpRedirectProvenance (HttpRedirectGenerated) false false))]
    [request
      (match (redirect.redirect-request
        source
        (http.HttpMethod (byte_buf.from-string "POST"))
        (http.HttpRequestPlanFixed 12)
        headers
        (& sources))
        [(HttpRedirectRequestOk value) value]
        [_ (io.panic "invalid fixture request")])]
    [response
      (fixture-head
        "HTTP/1.1 303 See Other\r\nLocation: /private?q=peer-query\r\nContent-Length: 0\r\n\r\n")]
    (match (redirect.plan-redirect
      (& request)
      (& response)
      (& (redirect.default-redirect-policy))
      (& (redirect.redirect-history-empty)))
      [(HttpRedirectFreshExchange approved) approved]
      [_ (io.panic "expected 303 rewrite")])))

(define (challenge [realm : String]) : String
  (str_cat.str-cat
    "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Other x==, Mystery realm=\""
    realm
    "\"\r\nContent-Length: 0\r\n\r\n"))

(define (reply [context : i64]) : String
  (cond
    [(= context 0)
      (match scenario
        [(UnboundSuccess) "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"]
        [(Proxy)
          "HTTP/1.1 407 Proxy\r\nProxy-Authenticate: Mystery\r\nContent-Length: 0\r\n\r\n"]
        [(Malformed)
          "HTTP/1.1 401 Bad\r\nWWW-Authenticate: Bad realm=\"peer-unsafe\r\nContent-Length: 0\r\n\r\n"]
        [_ (challenge "secret-space")])]
    [else
      (match scenario
        [(Trailer)
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: X-Check\r\n\r\n0\r\nX-Check: ok\r\n\r\n"]
        [(or (Success) (Capped))
          "HTTP/1.1 103 Early\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"]
        [(RedirectBudget)
          (if (= context 1)
            "HTTP/1.1 303 Other\r\nLocation: https://another.test/elsewhere\r\nContent-Length: 0\r\n\r\n"
            (challenge "secret-space"))]
        [(Repeat) (challenge "secret-space")]
        [(Alternating)
          (challenge
            (if (= context 1)
              "next"
              "secret-space"))]
        [(Limit) (challenge "next")]
        [(NextProxy)
          "HTTP/1.1 407 Proxy\r\nProxy-Authenticate: Mystery\r\nContent-Length: 0\r\n\r\n"]
        [_
          "HTTP/1.1 103 Early\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"])]))

(define (read-wire [context : i64] [output : (&mut bytes)]) : exchange.HttpExchangeIo
  (when
    (> context 0)
    (match scenario
      [(AdapterCancelRead)
        (return (exchange.HttpExchangeTerminal (body.HttpBodyCancelled)))]
      [(AdapterTimeoutRead)
        (return (exchange.HttpExchangeTerminal (body.HttpBodyTimeout)))]
      [_ unit]))
  (let
    [text (reply context)]
    [data : (& text bytes) (byte_buf.str-as-bytes (& text))]
    [count
      (math.i64-min
        (- (byte_buf.bytes-length data) read-at)
        (byte_buf.bytes-mut-length output))]
    (when
      (= count 0)
      (return (exchange.HttpExchangeTerminal (body.HttpBodyOrderlyEof))))
    (for [i (iterator.range 0 count)]
      (byte_buf.bytes-set! output i (byte_buf.bytes-ref data (+ read-at i))))
    (+= read-at count)
    (exchange.HttpExchangeProgress count)))

(define (ordinary-write [context : i64] [data : (& bytes)]) : exchange.HttpExchangeIo
  (test.assert-true
    (or (= context 0) (and (= scenario (RedirectBudget)) (= context 2)))
    "only unauthenticated requests use ordinary write")
  (exchange.HttpExchangeProgress (byte_buf.bytes-length data)))

(define (close-wire [context : i64]) : unit
  (test.assert-i64-eq
    context
    closes
    "each fresh connection closes exactly once")
  (+= closes 1))

(define (adapter [context : i64]) : exchange.HttpExchangeAdapter
  (exchange.exchange-adapter
    context
    read-wire
    ordinary-write
    close-wire
    (body.HttpBodyPlainTransport)))

(define (value-text) : String
  (match scenario
    [(WrongScheme) "Other not-selected"]
    [(BadFrame) "Mystery ok\r\nProxy-Authorization: nope"]
    [(TooManyParams)
      (let
        [text (byte_buf.from-string "Mystery p0=t")]
        (for [i (iterator.range 1 65)]
          (set!
            text
            (byte_buf.append-string
              text
              (str_cat.str-cat ",p" (string.int->string i) "=t"))))
        (byte_buf.bytes-to-string (byte_buf.as-bytes (& text))))]
    [(DuplicateParam) "Mystery x=1, X=2"]
    [(BadQuote) "Mystery x=\"truncated"]
    [(Params) "Mystery x=\"a,\\\"b\", y=t"]
    [_ "mYsTeRy synthetic-token=="]))

(define (expected-wire) : String
  (str_cat.str-cat
    "GET /private?q=peer-query HTTP/1.1\r\nHost: unit.test\r\nAuthorization: "
    (value-text)
    "\r\n\r\n"))

(define (assert-zero [data : (Ptr u8)] [size : i64]) : unit
  (for [i (iterator.range 0 size)]
    (test.assert-i64-eq
      (cast
        (unsafe
          (ptr-read (ptr-offset data i)))
        : i64)
      0
      "wiped allocation")))

(define (synthetic-sink [context : i64] [ptr : (Ptr u8)] [count : i64]) : exchange.HttpExchangeIo
  (test.assert-i64-eq context opens "native writer identity")
  (let
    [text (expected-wire)]
    [expected : (& text bytes) (byte_buf.str-as-bytes (& text))]
    [n (math.i64-min count 7)]
    (when
      (= accepted 0)
      (set! frame-ptr ptr)
      (set! frame-size (byte_buf.bytes-length expected)))
    (for [i (iterator.range 0 count)]
      (test.assert-true
        (=
          (unsafe
            (ptr-read (ptr-offset ptr i)))
          (byte_buf.bytes-ref expected (+ accepted i)))
        "exact frame bytes"))
    (+= writes 1)
    (match scenario
      [(AdapterCancelWrite)
        (return (exchange.HttpExchangeTerminal (body.HttpBodyCancelled)))]
      [(AdapterTimeoutWrite)
        (return (exchange.HttpExchangeTerminal (body.HttpBodyTimeout)))]
      [(BadCount) (return (exchange.HttpExchangeProgress (+ count 1)))]
      [(Terminal)
        (return (exchange.HttpExchangeTerminal (body.HttpBodyIoFailure)))]
      [_ unit])
    (when (= writes 1) (return (exchange.HttpExchangeWouldBlock)))
    (+= accepted n)
    (exchange.HttpExchangeProgress n)))

(define (write-sensitive
  [context : i64]
  [offer : (& offer (wire.SensitiveOffer frame))]
  [offset : i64]
  [count : i64]) : exchange.HttpExchangeIo
  (assert-zero source-ptr source-size)
  (test.assert-i64-eq context opens "bound transport context")
  (test.assert-i64-eq offset accepted "partial send offset")
  (test.assert-true
    (and
      (> count 0)
      (<= count 13)
      (<= count (- (string-length (expected-wire)) offset)))
    "checked range")
  (unsafe
    (wire.emit-offer offer context synthetic-sink)))

(define (open [origin : (& r url.HttpOrigin)] [target : (& r bytes)]) : wire.OpenResult
  (assert-zero source-ptr source-size)
  (when
    (match scenario
      [(OpenFailure) true]
      [_ false])
    (return (wire.OpenFailed)))
  (assert-zero frame-ptr frame-size)
  (test.assert-i64-eq
    closes
    (+ opens 1)
    "previous response closed before opening")
  (+= opens 1)
  (set! read-at 0)
  (set! accepted 0)
  (set! writes 0)
  (let
    [key
      (str_cat.str-cat
        (url.http-origin-key origin)
        (byte_buf.bytes-to-string target))]
    (wire.Opened
      (wire.bind-transport
        (match scenario
          [(WrongTransport) "https://unit.test:443/elsewhere"]
          [_ key])
        opens
        read-wire
        ordinary-write
        close-wire
        (body.HttpBodyPlainTransport)
        write-sensitive))))

(define (control [interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
  (when
    (and (= writes 1) (= accepted 0))
    (test.assert-true
      (= interest (exchange.HttpExchangeWritable))
      "WouldBlock waits for write readiness"))
  (match scenario
    [(CancelBefore) (exchange.HttpExchangeCancel)]
    [(CancelAfterProvider)
      (if (> provider-calls 0)
        (exchange.HttpExchangeCancel)
        (exchange.HttpExchangeContinue))]
    [(CancelWrite)
      (if (> accepted 0)
        (exchange.HttpExchangeCancel)
        (exchange.HttpExchangeContinue))]
    [(TimeoutRead)
      (if (and (> frame-size 0) (= accepted frame-size))
        (exchange.HttpExchangeTimeout)
        (exchange.HttpExchangeContinue))]
    [_ (exchange.HttpExchangeContinue)]))

(define (provide [request : (& request (origin_auth.ProviderRequest r c))]) : origin_auth.ProviderResult
  (+= provider-calls 1)
  (test.assert-i64-eq request.attempt provider-calls "attempt number")
  (test.assert-true
    (and
      (> request.operations-left 0)
      (>= request.max-attempts request.attempt))
    "provider budget")
  (test.assert-true
    (match (deref request.replay)
      [(HttpRedirectBodyDrop) true]
      [_ false])
    "303 discarded original body")
  (test.assert-i64-eq
    (auth.challenge-count request.challenges)
    2
    "ordered challenges")
  (test.assert-true
    (string.eq (byte_buf.bytes-to-string request.method) "GET")
    "rewritten method")
  (test.assert-true
    (string.eq
      (byte_buf.bytes-to-string request.target)
      "/private?q=peer-query")
    "approved target")
  (match scenario
    [(Declines) (return (origin_auth.Decline))]
    [_ unit])
  (let
    [text (value-text)]
    [origin-url
      (checked-url
        (match scenario
          [(WrongOrigin) "https://unit.test:444/"]
          [_ "https://unit.test:443/"]))]
    [realm
      (match scenario
        [(WrongRealm) "Secret-space"]
        [(AbsentRealm) ""]
        [_
          (if (= provider-calls 1)
            "secret-space"
            "next")])]
    (match (secret.bytes-from-bytes
      (byte_buf.str-as-bytes (& text))
      (string-length text))
      [(SecretBytesOk owner)
        (set! source-size (secret.bytes-length (& owner)))
        (match (unsafe
          (secret.bytes-read-pointer (& owner) 0 source-size))
          [(SecretReadOk ptr) (set! source-ptr ptr)]
          [_ (io.panic "fixture owner")])
        (when
          (match scenario
            [(ProviderError) true]
            [_ false])
          (secret.close-bytes owner)
          (return (origin_auth.ProviderFailed)))
        (origin_auth.Supply
          (wire.credential
            (url.http-url-origin (& origin-url))
            (match scenario
              [(NoSelection) 2]
              [_ 1])
            (match scenario
              [(AbsentRealm) false]
              [_ true])
            (byte_buf.from-string realm)
            owner))]
      [_ (io.panic "fixture allocation")])))

(define (finish [stream : exchange.HttpExchangeBody] [offset : i64]) : unit
  (let
    [output (byte_buf.from-string " ")]
    (match (exchange.exchange-body-step
      stream
      (exchange.HttpExchangeContinue)
      (byte_buf.as-mut-bytes (&mut output)))
      [(HttpExchangeBodyComplete head complete counts disposition)
        (test.assert-i64-eq head.status.code 200 "completed response head")
        (test.assert-i64-eq
          offset
          (if (= scenario (Success))
            2
            0)
          "streamed payload")
        (test.assert-i64-eq complete.decoded offset "completed payload")
        (test.assert-i64-eq
          counts.request-head-accepted
          accepted
          "accepted wire count")
        (test.assert-i64-eq
          accepted
          (string-length (expected-wire))
          "all request bytes accepted")
        (test.assert-i64-eq
          counts.response-head-consumed
          (- (string-length (reply opens)) complete.wire-consumed)
          "interim and final head counts")
        (when
          (= scenario (Trailer))
          (test.assert-i64-eq complete.trailers.len 1 "approved retry trailer"))
        (match disposition
          [(HttpExchangeReusable connection)
            (exchange.exchange-close connection)]
          [_ (io.panic "expected reusable completion")])]
      [(HttpExchangeBodyPending _ next) (finish next offset)]
      [(HttpExchangeBodyData n next)
        (test.assert-i64-eq n 1 "one payload byte")
        (let
          [expected : String "ok"]
          (test.assert-true
            (=
              (byte_buf.bytes-ref (byte_buf.as-bytes (& output)) 0)
              (byte_buf.bytes-ref (byte_buf.str-as-bytes (& expected)) offset))
            "streamed byte"))
        (finish next (+ offset n))]
      [_ (io.panic "unexpected response body")])))

(define (validate
  [result : origin_auth.AuthResult]
  [attempts : i64]
  [failure : wire.AuthFailure]) : unit
  (match result
    [(AuthenticatedResponse n body)
      (test.assert-true
        (match scenario
          [(or (Success) (Capped) (Params) (Trailer) (UnboundSuccess)) true]
          [_ false])
        "unexpected success")
      (test.assert-i64-eq n attempts "success attempts")
      (let
        [response (exchange.exchange-response-head (& body))]
        (test.assert-i64-eq response.status.code 200 "final head"))
      (when
        (= scenario (UnboundSuccess))
        (exchange.exchange-abandon-body body)
        (return unit))
      (if (= scenario (Capped))
        (let
          [before read-at]
          [limit
            (match (collect.collect-limit 1)
              [(HttpCollectLimitOk cap) cap]
              [_ (io.panic "invalid fixture cap")])]
          (match (collect.collect-start body limit)
            [(HttpCollectFailed error)
              (test.assert-true
                (match error.cause
                  [(HttpCollectDeclaredSize size cap)
                    (and (= size 2) (= cap 1))]
                  [_ false])
                "refused declared size")
              (test.assert-i64-eq read-at before "refusal performs no read")]
            [_ (io.panic "expected cap refusal")]))
        (finish body 0))]
    [(AuthStopped n reason)
      (let
        [event (origin_auth.failure-event n reason)]
        (for [needle
          (array
            "peer-query"
            "peer-unsafe"
            "secret-space"
            "synthetic-token"
            "Mystery")]
          (test.assert-true
            (not (string.contains (& event) (& needle)))
            "redacted event")))
      (test.assert-true (= failure reason) "typed redacted failure")
      (test.assert-i64-eq n attempts "stopped attempts")]))

(define (in-session
  [step : exchange.HttpExchangeHeadStep]
  [approved : (& redirect.HttpRedirectExchange)]
  [session : (&mut origin_auth.AuthSession)]) : origin_auth.AuthResult
  (match step
    [(HttpExchangeHeadPending _ next)
      (in-session
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue))
        approved
        session)]
    [(HttpExchangeResponse body)
      (origin_auth.authenticate
        session
        approved
        body
        (& (origin_auth.AuthCallbacks provide open control)))]
    [_ (io.panic "original fixture exchange failed")]))

(define (fixture-request [approved : (& redirect.HttpRedirectExchange)]) : exchange.HttpExchangePreparation
  (let
    [destination
      (match scenario
        [(OtherRequest) (checked-url "https://unit.test/private?q=other")]
        [(OtherOrigin) (checked-url "http://unit.test/private?q=peer-query")]
        [_ (checked-url (url.http-url-to-string (& approved.request.url)))])]
    [headers
      (http.headers-append
        (http.headers-empty)
        (redirect.redirect-generated-field
          "Host"
          (redirect.redirect-host-value (& destination))))]
    [method
      (match scenario
        [(OtherMethod) (http.HttpMethod (byte_buf.from-string "HEAD"))]
        [_
          (http.HttpMethod
            (byte_buf.from-bytes
              (http.method-bytes (& approved.request.method))))])]
    [rules
      (match (policy.trailer-policy-add
        (policy.trailer-policy-empty)
        (http.HttpHeaderName (byte_buf.from-string "x-check"))
        (http.HttpHeaderPublic)
        (policy.HttpTrailerAtMostOnce))
        [(HttpTrailerPolicyAddOk result) result]
        [_ (io.panic "fixture policy")])]
    (when
      (= scenario (SentEmptyFixed))
      (http.headers-push!
        (&mut headers)
        (redirect.redirect-generated-field "Content-Length" "0")))
    (if (or
      (= scenario (Unbound))
      (= scenario (UnboundSuccess))
      (= scenario (Proxy)))
      (exchange.prepare-bodyless
        method
        (http.HttpRequestTarget
          (byte_buf.from-string (url.http-url-request-target (& destination))))
        headers
        (exchange.default-exchange-limits)
        rules)
      (exchange.prepare-url-request
        method
        (& destination)
        headers
        (exchange.default-exchange-limits)
        rules
        (match scenario
          [(SentFixedBody)
            (exchange.ExchangeUpload
              (http.HttpRequestBodyFixed 3)
              (encode.default-request-body-limits))]
          [(SentChunkedBody)
            (exchange.ExchangeUpload
              (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
              (encode.default-request-body-limits))]
          [(ChangedFraming) (exchange.ExchangeEmptyFixed)]
          [_ (exchange.ExchangeBodyless)])))))

(define (public-exchange
  [context : i64]
  [approved : (& redirect.HttpRedirectExchange)]) : exchange.HttpExchangeHeadStep
  (set! read-at 0)
  (match (fixture-request approved)
    [(HttpPrepared request)
      (exchange.exchange-head-step
        (exchange.begin-prepared
          (exchange.exchange-open (adapter context))
          request)
        (exchange.HttpExchangeContinue))]
    [_ (io.panic "initial start rejected")]))

(define (check-follow
  [first : origin_auth.AuthResult]
  [approved : (& redirect.HttpRedirectExchange)]
  [session : (&mut origin_auth.AuthSession)]) : unit
  (match first
    [(AuthenticatedResponse n body)
      (test.assert-i64-eq n 1 "one attempt on first target")
      (match (with
        ([response body exchange.exchange-abandon-body])
        (redirect.plan-redirect
          (& approved.request)
          (exchange.exchange-response-head (& response))
          (& (redirect.default-redirect-policy))
          (& approved.history)))
        [(HttpRedirectFreshExchange next)
          (test.assert-i64-eq
            (redirect.redirect-count (& next.history))
            2
            "both redirects retained")
          (validate
            (in-session (public-exchange 2 (& next)) (& next) session)
            1
            (wire.AttemptsExhausted))]
        [_ (io.panic "cross-origin fixture redirect rejected")])]
    [_ (io.panic "expected authenticated redirect")]))

(define (exercise
  [mode : Case]
  [attempts : i64]
  [providers : i64]
  [connections : i64]
  [failure : wire.AuthFailure]) : unit
  (set! scenario mode)
  (set! provider-calls 0)
  (set! opens 0)
  (set! closes 0)
  (set! accepted 0)
  (set! writes 0)
  (set! source-size 0)
  (set! frame-size 0)
  (set! read-at 0)
  (let
    [approved (plan)]
    [limits (origin_auth.default-driver-limits)]
    (set! limits.exchange.io-bytes 13)
    (match mode
      [(OneShot)
        (set! approved.request.body-plan (http.HttpRequestPlanFixed 5))]
      [(ChangedFraming)
        (set! approved.request.body-plan (http.HttpRequestPlanFixed 0))]
      [(BadPlan)
        (set!
          approved.target
          (http.HttpRequestTarget (byte_buf.from-string "/other")))]
      [(TamperedMethod)
        (set!
          approved.request.method
          (http.HttpMethod (byte_buf.from-string "PUT")))]
      [(FullHead)
        (set! limits.exchange.head (http.HttpHeadLimits 72 64 10 32 64))]
      [(FieldLimit) (set! limits.exchange.head.max-fields 1)]
      [(InvalidBudget) (set! limits.attempts 17)]
      [(SmallValue) (set! limits.value-bytes 3)]
      [(NoFuel) (set! limits.operations 2)]
      [(or (Limit) (RedirectBudget)) (set! limits.attempts 1)]
      [(EmptyBudget) (set! limits.attempts 0)]
      [_ unit])
    (match (origin_auth.new-session limits)
      [(BadSessionLimits)
        (test.assert-true (= mode (InvalidBudget)) "invalid limits rejected")]
      [(SessionReady session)
        (if (= mode (RedirectBudget))
          (check-follow
            (in-session
              (public-exchange 0 (& approved))
              (& approved)
              (&mut session))
            (& approved)
            (&mut session))
          (validate
            (in-session
              (public-exchange 0 (& approved))
              (& approved)
              (&mut session))
            attempts
            failure))])
    (assert-zero source-ptr source-size)
    (assert-zero frame-ptr frame-size)
    (test.assert-i64-eq provider-calls providers "provider calls")
    (test.assert-i64-eq opens connections "fresh exchange calls")
    (test.assert-i64-eq
      closes
      (+
        connections
        (match mode
          [(InvalidBudget) 0]
          [(RedirectBudget) 2]
          [_ 1]))
      "complete cleanup")))

(define (ordinary-auth-rejected) : unit
  (let
    [field (redirect.redirect-generated-field "aUtHoRiZaTiOn" "fixture")]
    (set! field.sensitivity (http.HttpHeaderSensitive))
    (match (exchange.prepare-bodyless
      (http.HttpMethod (byte_buf.from-string "GET"))
      (http.HttpRequestTarget (byte_buf.from-string "/"))
      (http.headers-append
        (http.headers-append
          (http.headers-empty)
          (redirect.redirect-generated-field "Host" "unit.test"))
        field)
      (exchange.default-exchange-limits)
      (policy.trailer-policy-empty))
      [(HttpPreparationRejected (HttpExchangeDedicatedAuthorization)) unit]
      [_ (io.panic "ordinary writer accepted Authorization")])))

(define (check-public-binding [mode : Case] [key : String] [accepted? : bool]) : unit
  (set! scenario mode)
  (set! closes 0)
  (let
    [approved (plan)]
    [prepared
      (match (fixture-request (& approved))
        [(HttpPrepared prepared) prepared]
        [_ (io.panic "fixture preparation")])]
    (match (wire.begin-public
      (wire.Opened
        (wire.bind-transport
          key
          0
          read-wire
          ordinary-write
          close-wire
          (body.HttpBodyPlainTransport)
          write-sensitive))
      prepared)
      [(PublicPending pending)
        (test.assert-true accepted? "only the prepared destination can bind")
        (exchange.exchange-abandon-head pending)]
      [(PublicFailed (TargetMismatch))
        (test.assert-true (not accepted?) "prepared binding accepted")]
      [_ (io.panic "unexpected binding result")]))
  (test.assert-i64-eq closes 1 "each binding releases its transport once"))

(define (main) : i64
  (ordinary-auth-rejected)
  (check-public-binding
    (Success)
    "https://unit.test:443/private?q=peer-query"
    true)
  (check-public-binding
    (OtherRequest)
    "https://unit.test:443/private?q=peer-query"
    false)
  (check-public-binding
    (Unbound)
    "https://unit.test:443/private?q=peer-query"
    false)
  (check-public-binding (Unbound) "" false)
  (exercise (Success) 1 1 1 (wire.InvalidLimits))
  (exercise (Capped) 1 1 1 (wire.InvalidLimits))
  (exercise (Params) 1 1 1 (wire.InvalidLimits))
  (exercise (Declines) 1 1 0 (wire.Declined))
  (exercise (ProviderError) 1 1 0 (wire.ProviderFailure))
  (exercise (Malformed) 1 0 0 (wire.MalformedChallenges))
  (exercise (WrongScheme) 1 1 0 (wire.InvalidValue))
  (exercise (WrongOrigin) 1 1 0 (wire.ScopeMismatch))
  (exercise (WrongRealm) 1 1 0 (wire.ScopeMismatch))
  (exercise (AbsentRealm) 1 1 0 (wire.ScopeMismatch))
  (exercise (WrongTransport) 1 1 1 (wire.TargetMismatch))
  (exercise (RedirectBudget) 1 1 1 (wire.AttemptsExhausted))
  (exercise (Repeat) 2 1 1 (wire.RepeatedChallenges))
  (exercise (Alternating) 3 2 2 (wire.RepeatedChallenges))
  (exercise (Limit) 1 1 1 (wire.AttemptsExhausted))
  (exercise (SmallValue) 1 1 0 (wire.ValueTooLarge))
  (exercise (BadFrame) 1 1 0 (wire.InvalidValue))
  (exercise (CancelBefore) 1 0 0 (wire.Cancelled))
  (exercise (CancelAfterProvider) 1 1 0 (wire.Cancelled))
  (exercise (CancelWrite) 1 1 1 (wire.Cancelled))
  (exercise (TimeoutRead) 1 1 1 (wire.Expired))
  (exercise (AdapterCancelRead) 1 1 1 (wire.Cancelled))
  (exercise (AdapterTimeoutRead) 1 1 1 (wire.Expired))
  (exercise (AdapterCancelWrite) 1 1 1 (wire.Cancelled))
  (exercise (AdapterTimeoutWrite) 1 1 1 (wire.Expired))
  (exercise (OtherRequest) 0 0 0 (wire.TargetMismatch))
  (exercise (OtherOrigin) 0 0 0 (wire.TargetMismatch))
  (exercise (OtherMethod) 0 0 0 (wire.TargetMismatch))
  (exercise (Unbound) 0 0 0 (wire.TargetMismatch))
  (exercise (UnboundSuccess) 0 0 0 (wire.InvalidLimits))
  (exercise (Trailer) 1 1 1 (wire.InvalidLimits))
  (exercise (BadCount) 1 1 1 (wire.TransportFailure))
  (exercise (Terminal) 1 1 1 (wire.TransportFailure))
  (exercise (NoFuel) 1 1 1 (wire.BudgetExhausted))
  (exercise (Proxy) 0 0 0 (wire.ProxyUnsupported))
  (exercise (NextProxy) 1 1 1 (wire.ProxyUnsupported))
  (exercise (OneShot) 1 0 0 (wire.BodyReplayRequired))
  (exercise (SentFixedBody) 1 0 0 (wire.BodyReplayRequired))
  (exercise (SentChunkedBody) 1 0 0 (wire.BodyReplayRequired))
  (exercise (SentEmptyFixed) 1 0 0 (wire.TargetMismatch))
  (exercise (ChangedFraming) 1 0 0 (wire.TargetMismatch))
  (exercise (BadPlan) 1 0 0 (wire.TargetMismatch))
  (exercise (TamperedMethod) 1 0 0 (wire.TargetMismatch))
  (exercise (DuplicateParam) 1 1 0 (wire.InvalidValue))
  (exercise (BadQuote) 1 1 0 (wire.InvalidValue))
  (exercise (TooManyParams) 1 1 0 (wire.ValueTooLarge))
  (exercise (NoSelection) 1 1 0 (wire.ScopeMismatch))
  (exercise (OpenFailure) 1 1 0 (wire.TransportFailure))
  (exercise (FullHead) 1 1 0 (wire.ValueTooLarge))
  (exercise (FieldLimit) 1 0 0 (wire.ValueTooLarge))
  (exercise (InvalidBudget) 0 0 0 (wire.InvalidLimits))
  (exercise (EmptyBudget) 0 0 0 (wire.AttemptsExhausted))
  42)