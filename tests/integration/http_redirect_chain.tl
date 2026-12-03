(import stdlib.byte_buf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_exchange as exchange)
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
  (Upload)
  (UploadFuel)
  (FixedZero)
  (Replay)
  (ChunkedReplay)
  (UnsafeMethod)
  (Loop)
  (HopLimit)
  (FuelBeforeOpen)
  (FuelInsideAuth)
  (AuthLimit)
  (ExpiredBeforeOpen)
  (ExpiredAfterWait)
  (ExpiredAfterProvider)
  (ExpiredOnFinalRead)
  (ExpiredOnProxyRead)
  (ExpiredOnRetryChallengeRead)
  (Cancelled)
  (WrongBinding))

(defenum Expected
  (ExpectResponse i64)
  (ExpectDriver wire.AuthFailure)
  (ExpectReplay)
  (ExpectLoop)
  (ExpectHopLimit))

(define scenario : Case
  (Upload))
(define opened : i64
  0)
(define closed : i64
  0)
(define writes : i64
  0)
(define reads : i64
  0)
(define providers : i64
  0)
(define sent : i64
  0)
(define clock-ms : i64
  0)
(define finished-upload : bool
  false)
(define offering-input : bool
  false)
(define producer-waits : i64
  0)
(define duplex-waits : i64
  0)
(define finish-input-ready : bool
  false)
(define upload-write-blocked : bool
  false)

(define (checked-url [text : String]) : url.HttpUrl
  (match (url.parse-http-url (& text) (url.default-url-limits))
    [(HttpUrlOk value) value]
    [_ (io.panic "invalid fixture URL")]))

(define (initial-method) : String
  (match scenario
    [(or (Upload) (UploadFuel) (Replay) (ChunkedReplay) (UnsafeMethod)) "POST"]
    [_ "GET"]))

(define (initial-framing) : String
  (match scenario
    [(or (Upload) (UploadFuel) (Replay)) "Content-Length: 3\r\n"]
    [(FixedZero) "Content-Length: 0\r\n"]
    [(ChunkedReplay) "Transfer-Encoding: chunked\r\n"]
    [_ ""]))

(define (target-at [hop : i64]) : String
  (cond
    [(= hop 0) "/start?x=1"]
    [(= scenario (Upload))
      (match hop
        [1 "/start?x=1"]
        [(or 2 3) "/private?q=2"]
        [_ "/done"])]
    [else
      (if (= hop 3)
        "/last"
        "/next")]))

(define (origin-at [hop : i64]) : String
  (if (and (= scenario (Upload)) (>= hop 2))
    "https://other.test:443"
    "https://unit.test:443"))

(define (expected-wire [hop : i64]) : String
  (let
    [method
      (if (= hop 0)
        (initial-method)
        "GET")]
    [host
      (if (and (= scenario (Upload)) (>= hop 2))
        "other.test"
        "unit.test")]
    [same-origin-fields
      (if (string.eq host "unit.test")
        "Cookie: session=fixture\r\nX-Scope: local\r\n"
        "")]
    [framing
      (if (= hop 0)
        (initial-framing)
        (if (= scenario (FixedZero))
          "Content-Length: 0\r\n"
          ""))]
    [authorization
      (if (or
        (and (= scenario (Upload)) (= hop 3))
        (and
          (or
            (= scenario (FixedZero))
            (= scenario (FuelInsideAuth))
            (= scenario (AuthLimit))
            (= scenario (ExpiredOnFinalRead))
            (= scenario (ExpiredOnRetryChallengeRead)))
          (= hop 2)))
        "Authorization: Basic Zml4dHVyZQ==\r\n"
        "")]
    [content-type
      (if (and (= hop 0) (string.eq method "POST"))
        "Content-Type: text/plain\r\n"
        "")]
    (str_cat.str-cat
      method
      " "
      (target-at hop)
      " HTTP/1.1\r\n"
      same-origin-fields
      "Host: "
      host
      "\r\n"
      content-type
      framing
      authorization
      "\r\n"
      (if (and (= hop 0) (or (= scenario (Upload)) (= scenario (Replay))))
        "abc"
        ""))))

(define (challenge) : String
  "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"fixture\"\r\nContent-Length: 0\r\n\r\n")

(define (terminal) : String
  "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")

(define (reply [hop : i64]) : String
  (match scenario
    [(Upload)
      (match hop
        [0
          "HTTP/1.1 303 See Other\r\nLocation: /start?x=1\r\nContent-Length: 3\r\n\r\nold"]
        [1
          "HTTP/1.1 307 Temporary Redirect\r\nLocation: https://other.test/private?q=2#local\r\nContent-Length: 0\r\n\r\n"]
        [2 (challenge)]
        [3
          "HTTP/1.1 308 Permanent Redirect\r\nLocation: /done\r\nContent-Length: 0\r\n\r\n"]
        [_ (terminal)])]
    [_
      (match hop
        [0
          "HTTP/1.1 307 Temporary Redirect\r\nLocation: /next\r\nContent-Length: 2\r\n\r\nno"]
        [1
          (match scenario
            [(ExpiredOnProxyRead)
              "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n"]
            [(Loop)
              "HTTP/1.1 308 Permanent Redirect\r\nLocation: /start?x=1#ignored\r\nContent-Length: 0\r\n\r\n"]
            [(HopLimit)
              "HTTP/1.1 308 Permanent Redirect\r\nLocation: /last\r\nContent-Length: 0\r\n\r\n"]
            [_ (challenge)])]
        [2
          (cond
            [(= scenario (ExpiredOnRetryChallengeRead)) (challenge)]
            [(= scenario (AuthLimit))
              "HTTP/1.1 308 Permanent Redirect\r\nLocation: /last\r\nContent-Length: 0\r\n\r\n"]
            [else (terminal)])]
        [_ (challenge)])]))

(define (read-wire [hop : i64] [output : (&mut bytes)]) : exchange.HttpExchangeIo
  (let
    [wire (expected-wire hop)]
    (when
      (or
        (< sent (string-length wire))
        (and
          (= hop 0)
          (or
            (= scenario (Upload))
            (= scenario (UploadFuel))
            (= scenario (Replay)))
          (not finished-upload)))
      (when
        (and (= scenario (Upload)) (= hop 0) (= sent (string-length wire)))
        (set! finish-input-ready true))
      (return (exchange.HttpExchangeWouldBlock)))
    (test.assert-i64-eq reads 0 "one read per completed head")
    (+= reads 1)
    (let
      [text (reply hop)]
      [data (byte_buf.str-as-bytes (& text))]
      [size (byte_buf.bytes-length data)]
      (test.assert-true
        (<= size (byte_buf.bytes-length output))
        "fixture fits receive buffer")
      (for [i (iterator.range 0 size)]
        (byte_buf.bytes-set! output i (byte_buf.bytes-ref data i)))
      (when
        (or
          (and (= scenario (ExpiredOnProxyRead)) (= hop 1))
          (and
            (or
              (= scenario (ExpiredOnFinalRead))
              (= scenario (ExpiredOnRetryChallengeRead)))
            (= hop 2)))
        (set! clock-ms 10))
      (exchange.HttpExchangeProgress size))))

(define (write-wire [hop : i64] [data : (& bytes)]) : exchange.HttpExchangeIo
  (let
    [text (expected-wire hop)]
    [expected (byte_buf.str-as-bytes (& text))]
    [size (byte_buf.bytes-length data)]
    (when
      (and
        (= scenario (Upload))
        (= hop 0)
        (= size 3)
        (not upload-write-blocked))
      (set! upload-write-blocked true)
      (return (exchange.HttpExchangeWouldBlock)))
    (test.assert-true
      (<= (+ sent size) (byte_buf.bytes-length expected))
      "request length")
    (for [i (iterator.range 0 size)]
      (test.assert-i64-eq
        (cast (byte_buf.bytes-ref data i) : i64)
        (cast (byte_buf.bytes-ref expected (+ sent i)) : i64)
        "exact public request bytes"))
    (+= writes 1)
    (+= sent size)
    (exchange.HttpExchangeProgress size)))

(define (sensitive-sink [hop : i64] [ptr : (Ptr u8)] [size : i64]) : exchange.HttpExchangeIo
  (let
    [text (expected-wire hop)]
    [expected (byte_buf.str-as-bytes (& text))]
    (test.assert-true
      (<= (+ sent size) (byte_buf.bytes-length expected))
      "sensitive request length")
    (for [i (iterator.range 0 size)]
      (test.assert-i64-eq
        (cast
          (unsafe
            (ptr-read (ptr-offset ptr i)))
          : i64)
        (cast (byte_buf.bytes-ref expected (+ sent i)) : i64)
        "exact authenticated request bytes"))
    (+= writes 1)
    (+= sent size)
    (exchange.HttpExchangeProgress size)))

(define (write-sensitive
  [hop : i64]
  [offer : (& offer (wire.SensitiveOffer frame))]
  [offset : i64]
  [count : i64]) : exchange.HttpExchangeIo
  (test.assert-i64-eq offset sent "sensitive write cursor")
  (test.assert-i64-eq
    count
    (- (string-length (expected-wire hop)) offset)
    "sensitive offer covers the remaining head")
  (unsafe
    (wire.emit-offer offer hop sensitive-sink)))

(define (close-wire [hop : i64]) : unit
  (test.assert-i64-eq
    hop
    closed
    "each connection closed once, in opening order")
  (+= closed 1)
  (when (= scenario (ExpiredBeforeOpen)) (set! clock-ms 10)))

(define (open-wire [origin : (& r url.HttpOrigin)] [target : (& r bytes)]) : wire.OpenResult
  (let
    [hop opened]
    [key (url.http-origin-key origin)]
    [path (byte_buf.bytes-to-string target)]
    (test.assert-i64-eq closed hop "old response closed before fresh open")
    (test.assert-true (string.eq key (origin-at hop)) "canonical opened origin")
    (test.assert-true
      (string.eq path (target-at hop))
      "wire target passed to opener")
    (+= opened 1)
    (set! sent 0)
    (set! reads 0)
    (wire.Opened
      (wire.bind-transport
        (if (= scenario (WrongBinding))
          "https://wrong.test:443/"
          (str_cat.str-cat key path))
        hop
        read-wire
        write-wire
        close-wire
        (body.HttpBodyPlainTransport)
        write-sensitive))))

(define (read-clock) : i64
  clock-ms)

(define (control [interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
  (match interest
    [(HttpExchangeUploadInput)
      (test.assert-true
        (not offering-input)
        "available input needs no producer wait")
      (+= producer-waits 1)]
    [(HttpExchangeDuplex) (+= duplex-waits 1)]
    [_ unit])
  (when (and (= closed 1) (= scenario (ExpiredAfterWait))) (set! clock-ms 10))
  (if (and (= closed 1) (= scenario (Cancelled)))
    (exchange.HttpExchangeCancel)
    (exchange.HttpExchangeContinue)))

(define (provide [request : (& request (auth.ProviderRequest r c))]) : auth.ProviderResult
  (let
    [hop opened]
    [account (checked-url (origin-at (- hop 1)))]
    [value : String "Basic Zml4dHVyZQ=="]
    (+= providers 1)
    (test.assert-i64-eq providers 1 "one selected challenge")
    (test.assert-i64-eq
      closed
      opened
      "401 abandoned before credential provider")
    (test.assert-i64-eq request.attempt 1 "first auth attempt across redirects")
    (test.assert-true
      (string.eq (url.http-origin-key request.origin) (origin-at (- hop 1)))
      "provider gets challenged origin")
    (test.assert-true
      (string.eq
        (byte_buf.bytes-to-string request.target)
        (target-at (- hop 1)))
      "provider gets challenged target")
    (when
      (= scenario (FuelInsideAuth))
      (test.assert-i64-eq
        request.operations-left
        1
        "both public exchanges spent shared fuel"))
    (when (= scenario (ExpiredAfterProvider)) (set! clock-ms 10))
    (match (secret.bytes-from-bytes
      (byte_buf.str-as-bytes (& value))
      (string-length value))
      [(SecretBytesOk owner)
        (auth.Supply
          (wire.credential
            (url.http-url-origin (& account))
            0
            true
            (byte_buf.from-string "fixture")
            owner))]
      [_ (io.panic "fixture credential allocation")])))

(define (request) : redirect.HttpRedirectRequest
  (let
    [plan
      (match scenario
        [(or (Upload) (UploadFuel) (Replay)) (http.HttpRequestPlanFixed 3)]
        [(FixedZero) (http.HttpRequestPlanFixed 0)]
        [(ChunkedReplay)
          (http.HttpRequestPlanChunked
            (http.Http11ChunkedAuthorized)
            (http.header-name-set-empty))]
        [_ (http.HttpRequestPlanNone)])]
    [headers (http.headers-empty)]
    [sources
      (array
        (redirect.HttpRedirectProvenance
          (redirect.HttpRedirectCaller)
          false
          false)
        (redirect.HttpRedirectProvenance
          (redirect.HttpRedirectCaller)
          true
          false)
        (redirect.HttpRedirectProvenance
          (redirect.HttpRedirectGenerated)
          false
          false)
        (redirect.HttpRedirectProvenance
          (redirect.HttpRedirectCaller)
          false
          true))]
    (http.headers-push!
      (&mut headers)
      (http.HttpHeaderField
        (http.HttpHeaderName (byte_buf.from-string "Cookie"))
        (http.HttpHeaderValue (byte_buf.from-string "session=fixture"))
        (http.HttpHeaderSensitive)))
    (http.headers-push!
      (&mut headers)
      (redirect.redirect-generated-field "X-Scope" "local"))
    (http.headers-push!
      (&mut headers)
      (redirect.redirect-generated-field "Host" "unit.test"))
    (when
      (string.eq (initial-method) "POST")
      (http.headers-push!
        (&mut headers)
        (redirect.redirect-generated-field "Content-Type" "text/plain")))
    (let
      [count (http.headers-len (& headers))]
      (match (redirect.redirect-request
        (checked-url "https://unit.test/start?x=1")
        (http.HttpMethod (byte_buf.from-string (initial-method)))
        plan
        headers
        (slice-view (& sources) 0 count))
        [(HttpRedirectRequestOk value) value]
        [_ (io.panic "fixture provenance")]))))

(define (produce
  [upload : chain.ChainUpload]
  [input : (exchange.HttpExchangeUploadInput input)]) : chain.ChainStep
  (set! offering-input (exchange.upload-has-input? input))
  (chain.upload-step upload input))

(define (drive [step : chain.ChainStep]) : chain.ChainStep
  (while (match (& step)
    [(ChainUploading _) true]
    [_ false])
    (match step
      [(ChainUploading upload)
        (let
          [empty (http.headers-empty)]
          [payload : String "abc"]
          [counts (chain.upload-counts (& upload))]
          [finished? (chain.upload-finish-accepted? (& upload))]
          (set! finished-upload finished?)
          (set!
            step
            (cond
              [(or (= scenario (ChunkedReplay)) (= scenario (UploadFuel)))
                (produce upload (exchange.HttpExchangeUploadPoll))]
              [(= counts.request-payload-consumed 0)
                (if (and (= scenario (Upload)) (= producer-waits 0))
                  (produce upload (exchange.HttpExchangeUploadPoll))
                  (produce
                    upload
                    (exchange.HttpExchangeUploadPush
                      (byte_buf.str-as-bytes (& payload)))))]
              [(and
                  (not finished?)
                  (or (!= scenario (Upload)) finish-input-ready))
                (produce upload (exchange.HttpExchangeUploadFinish (& empty)))]
              [else (produce upload (exchange.HttpExchangeUploadPoll))])))]
      [_ (io.panic "expected initial upload")]))
  step)

(define (read-terminal [response : exchange.HttpExchangeBody]) : unit
  (let
    [snapshot (exchange.exchange-body-snapshot (& response))]
    [output (byte_buf.from-string "xx")]
    (test.assert-i64-eq snapshot.decoded 0 "terminal response returned unread")
    (test.assert-i64-eq
      snapshot.counts.response-body-consumed
      0
      "no terminal body wire consumed")
    (test.assert-i64-eq closed (- opened 1) "caller owns final connection")
    (match (exchange.exchange-body-step
      response
      (exchange.HttpExchangeContinue)
      (byte_buf.as-mut-bytes (&mut output)))
      [(HttpExchangeBodyData n next)
        (test.assert-i64-eq n 2 "caller receives buffered body")
        (test.assert-true
          (string.eq
            (byte_buf.bytes-to-string (byte_buf.as-bytes (& output)))
            "ok")
          "terminal bytes")
        (test.assert-i64-eq reads 1 "body read uses existing receive storage")
        (exchange.exchange-abandon-body next)]
      [_ (io.panic "expected terminal body data")])))

(define (exercise
  [mode : Case]
  [connections : i64]
  [redirects : i64]
  [attempts : i64]
  [expected : Expected]) : unit
  (set! scenario mode)
  (set! opened 0)
  (set! closed 0)
  (set! reads 0)
  (set! writes 0)
  (set! providers 0)
  (set! clock-ms 0)
  (set! finished-upload false)
  (set! offering-input false)
  (set! producer-waits 0)
  (set! duplex-waits 0)
  (set! finish-input-ready false)
  (set! upload-write-blocked false)
  (let
    [limits (auth.default-driver-limits)]
    [policy (redirect.default-redirect-policy)]
    (match mode
      [(Replay)
        (set! policy.unsafe-mode (redirect.HttpRedirectAllowUnsafeMethods))]
      [(ChunkedReplay)
        (set! policy.unsafe-mode (redirect.HttpRedirectAllowUnsafeMethods))]
      [(HopLimit) (set! policy.max-redirects 1)]
      [(or (FuelBeforeOpen) (UploadFuel)) (set! limits.operations 2)]
      [(FuelInsideAuth) (set! limits.operations 5)]
      [(or (AuthLimit) (ExpiredOnRetryChallengeRead)) (set! limits.attempts 1)]
      [_ unit])
    (match (drive
      (chain.start
        (request)
        policy
        limits
        (encode.default-request-body-limits)
        (trailers.trailer-policy-empty)
        (chain.ChainDeadline 10 read-clock)
        (auth.AuthCallbacks provide open-wire control)))
      [(ChainResponse progress response)
        (test.assert-i64-eq
          (redirect.redirect-count (& progress.history))
          redirects
          "redirect count")
        (test.assert-i64-eq progress.auth-attempts attempts "auth attempts")
        (match expected
          [(ExpectResponse status)
            (test.assert-i64-eq
              (exchange.exchange-response-head (& response)).status.code
              status
              "terminal response status")
            (if (= status 200)
              (read-terminal response)
              (begin
                (test.assert-i64-eq
                  closed
                  0
                  "refused response still caller-owned")
                (exchange.exchange-abandon-body response)))]
          [_
            (exchange.exchange-abandon-body response)
            (io.panic "expected chain failure")])]
      [(ChainStopped progress reason)
        (test.assert-i64-eq
          (redirect.redirect-count (& progress.history))
          redirects
          "stopped redirect count")
        (test.assert-i64-eq
          progress.auth-attempts
          attempts
          "stopped auth attempts")
        (match reason
          [(ChainDriverStopped actual)
            (match expected
              [(ExpectDriver wanted)
                (unless
                  (= actual wanted)
                  (let
                    [event (auth.failure-event progress.auth-attempts actual)]
                    (io.panic event)))]
              [_ (io.panic "unexpected driver failure")])]
          [(ChainRedirectRejected (HttpRedirectReplayRequired))
            (match expected
              [(ExpectReplay) unit]
              [_ (io.panic "unexpected replay requirement")])]
          [(ChainRedirectRejected (HttpRedirectLoop))
            (match expected
              [(ExpectLoop) unit]
              [_ (io.panic "unexpected redirect loop")])]
          [(ChainRedirectRejected (HttpRedirectLimitReached))
            (match expected
              [(ExpectHopLimit) unit]
              [_ (io.panic "unexpected redirect limit")])]
          [_ (io.panic "unexpected chain failure category")])]
      [_ (io.panic "unexpected upload owner")]))
  (test.assert-i64-eq opened connections "no extra connection opened")
  (test.assert-i64-eq closed connections "all owners released")
  (when
    (= mode (Upload))
    (test.assert-i64-eq producer-waits 1 "poll waits once for producer input")
    (test.assert-i64-eq
      duplex-waits
      1
      "adapter write block preserves duplex wait"))
  (when
    (= mode (UploadFuel))
    (test.assert-i64-eq producer-waits 0 "exhausted upload cannot wait"))
  (when
    (= mode (WrongBinding))
    (test.assert-i64-eq writes 0 "no write on mismatched binding")))

(define (main) : i64
  (exercise (Upload) 5 3 1 (ExpectResponse 200))
  (exercise (UploadFuel) 1 0 0 (ExpectDriver (wire.BudgetExhausted)))
  (exercise (FixedZero) 3 1 1 (ExpectResponse 200))
  (exercise (Replay) 1 0 0 (ExpectReplay))
  (exercise (ChunkedReplay) 1 0 0 (ExpectReplay))
  (exercise (UnsafeMethod) 1 0 0 (ExpectResponse 307))
  (exercise (Loop) 2 1 0 (ExpectLoop))
  (exercise (HopLimit) 2 1 0 (ExpectHopLimit))
  (exercise (FuelBeforeOpen) 1 0 0 (ExpectDriver (wire.BudgetExhausted)))
  (exercise (FuelInsideAuth) 3 1 1 (ExpectDriver (wire.BudgetExhausted)))
  (exercise (AuthLimit) 4 2 1 (ExpectDriver (wire.AttemptsExhausted)))
  (exercise (ExpiredBeforeOpen) 1 0 0 (ExpectDriver (wire.Expired)))
  (exercise (ExpiredAfterWait) 1 0 0 (ExpectDriver (wire.Expired)))
  (exercise (ExpiredAfterProvider) 2 1 1 (ExpectDriver (wire.Expired)))
  (exercise (ExpiredOnProxyRead) 2 1 0 (ExpectDriver (wire.Expired)))
  (exercise (ExpiredOnRetryChallengeRead) 3 1 1 (ExpectDriver (wire.Expired)))
  (exercise (ExpiredOnFinalRead) 3 1 1 (ExpectDriver (wire.Expired)))
  (exercise (Cancelled) 1 0 0 (ExpectDriver (wire.Cancelled)))
  (exercise (WrongBinding) 1 0 0 (ExpectDriver (wire.TargetMismatch)))
  42)