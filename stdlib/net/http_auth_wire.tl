;# Checked construction of a single origin Authorization field. The transport
;# receives a borrow of a private cleanup-owned wire image. Public request
;# serialization, diagnostics and the provider never receive that image.
(import stdlib.byte_buf)
(import stdlib.crypto_secret as secret)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.net.http_auth as auth)
(import stdlib.net.http_types as http)
(import stdlib.net.http_head_codec as codec)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.url)
(import stdlib.string)

;: The provider explicitly selects one advertised challenge. Realm absence
;: differs from an advertised empty realm. Realm bytes are case sensitive.
(defstruct OriginCredential
  (:cleanup close-credential)
  (origin String (:opaque))
  (challenge i64 (:opaque))
  (has-realm bool (:opaque))
  (realm byte_buf.ByteBuf (:opaque))
  (value secret.SecretBytes (:opaque) (:owned)))

;: Move the supplied secret field value into a credential for the provider's
;: chosen origin, challenge index and realm.
(define (credential
  [origin : url.HttpOrigin]
  [challenge : i64]
  [has-realm : bool]
  [realm : byte_buf.ByteBuf]
  [value : secret.SecretBytes]) : OriginCredential
  (OriginCredential
    (url.http-origin-key (& origin))
    challenge
    has-realm
    (byte_buf.from-bytes (byte_buf.as-bytes (& realm)))
    value))

;: Compare the lengths and bytes of two public metadata fields, preserving
;: case.
(define (same-bytes? [a : (& a bytes)] [b : (& b bytes)]) : bool
  (when (!= (byte_buf.bytes-length a) (byte_buf.bytes-length b)) (return false))
  (for [i (iterator.range 0 (byte_buf.bytes-length a))]
    (when (!= (byte_buf.bytes-ref a i) (byte_buf.bytes-ref b i)) (return false)))
  true)

;: Require an exact match for the advertised realm, including whether the realm
;: parameter was present.
(define (realm-matches?
  [choice : (& OriginCredential)]
  [item : (& item auth.HttpAuthChallenge)]) : bool
  (let
    [realm : String "realm"]
    (for [i (iterator.range 0 (auth.param-count item))]
      (let
        [param : (& item auth.HttpAuthParam) (auth.param-ref item i)]
        (when
          (same-bytes?
            (byte_buf.as-bytes (& param.name))
            (byte_buf.str-as-bytes (& realm)))
          (return
            (and
              choice.has-realm
              (same-bytes?
                (byte_buf.as-bytes (& choice.realm))
                (byte_buf.as-bytes (& param.value))))))))
    (and (not choice.has-realm) (= (byte_buf.len (& choice.realm)) 0))))

;: Classify the secret field value as valid, malformed, or over the parameter-
;: count limit.
(defenum CredentialCheck
  (:must-use)
  (SyntaxOk)
  (SyntaxError)
  (ParameterLimit))

;: Scan one checked secret range in place. Never materialize its token or
;: quoted values. The 64-parameter ceiling bounds case-insensitive duplicate checks.
(unsafe
  (define (check-credential [data : (Ptr u8)] [size : i64] [scheme : (& bytes)]) : CredentialCheck
    (let
      [pos : i64 0]
      [n : i64 (byte_buf.bytes-length scheme)]
      [byte-at : (-> i64 u8)
        (lambda ([index : i64]) : u8
          (unsafe
            (ptr-read (ptr-offset data index))))]
      (when (or (= n 0) (> n size)) (return (SyntaxError)))
      (while (< pos n)
        (let
          [ch (byte-at pos)]
          (unless
            (and
              (http.token-byte? ch)
              (=
                (http.ascii-lower ch)
                (http.ascii-lower (byte_buf.bytes-ref scheme pos))))
            (return (SyntaxError))))
        (+= pos 1))
      (when (= pos size) (return (SyntaxOk)))
      (unless (= (byte-at pos) 32) (return (SyntaxError)))
      (while (and (< pos size) (= (byte-at pos) 32))
        (+= pos 1))
      (when (= pos size) (return (SyntaxError)))
      (let
        [start : i64 pos]
        (while (and (< pos size) (auth.token68-byte? (byte-at pos)))
          (+= pos 1))
        (when
          (> pos start)
          (while (and (< pos size) (= (byte-at pos) 61))
            (+= pos 1))
          (when (= pos size) (return (SyntaxOk))))
        (set! pos start))
      (let
        [starts : (Array i64 64) (make-array i64 64)]
        [lengths : (Array i64 64) (make-array i64 64)]
        [count : i64 0]
        (while (< pos size)
          (let
            [start : i64 pos]
            (while (and (< pos size) (http.token-byte? (byte-at pos)))
              (+= pos 1))
            (when (= pos start) (return (SyntaxError)))
            (when (= count 64) (return (ParameterLimit)))
            (for [i (iterator.range 0 count)]
              (when
                (= (- pos start) (array-ref lengths i))
                (let
                  [j : i64 0]
                  (while (and
                    (< j (- pos start))
                    (=
                      (http.ascii-lower (byte-at (+ start j)))
                      (http.ascii-lower (byte-at (+ (array-ref starts i) j)))))
                    (+= j 1))
                  (when (= j (- pos start)) (return (SyntaxError))))))
            (set! (array-ref starts count) start)
            (set! (array-ref lengths count) (- pos start))
            (+= count 1))
          (while (and (< pos size) (codec.ows-byte? (byte-at pos)))
            (+= pos 1))
          (unless
            (and (< pos size) (= (byte-at pos) 61))
            (return (SyntaxError)))
          (+= pos 1)
          (while (and (< pos size) (codec.ows-byte? (byte-at pos)))
            (+= pos 1))
          (when (= pos size) (return (SyntaxError)))
          (if (= (byte-at pos) 34)
            (begin
              (+= pos 1)
              (while (and (< pos size) (!= (byte-at pos) 34))
                (when (= (byte-at pos) 92) (+= pos 1))
                (unless
                  (and (< pos size) (auth.quoted-payload-byte? (byte-at pos)))
                  (return (SyntaxError)))
                (+= pos 1))
              (when (= pos size) (return (SyntaxError)))
              (+= pos 1))
            (let
              [start : i64 pos]
              (while (and (< pos size) (http.token-byte? (byte-at pos)))
                (+= pos 1))
              (when (= pos start) (return (SyntaxError)))))
          (when (= pos size) (return (SyntaxOk)))
          (while (and (< pos size) (codec.ows-byte? (byte-at pos)))
            (+= pos 1))
          (unless
            (and (< pos size) (= (byte-at pos) 44))
            (return (SyntaxError)))
          (+= pos 1)
          (while (and (< pos size) (codec.ows-byte? (byte-at pos)))
            (+= pos 1)))
        (SyntaxError)))))

;: Provider metadata from the method, destination and action checked against the 401.
(defstruct ChallengeMetadata
  (origin url.HttpOrigin)
  (method byte_buf.ByteBuf)
  (target byte_buf.ByteBuf)
  (action redirect.HttpRedirectBodyAction)
  (challenges auth.HttpAuthChallenges))

;: Own the parsed challenges together with the single prepared retry.
(defstruct RetryMaterial
  (prepared exchange.HttpPreparedExchange (:opaque))
  (destination String (:opaque))
  (io-bytes i64 (:opaque))
  (limits http.HttpHeadLimits (:opaque))
  (upload? bool (:opaque))
  (source-origin source.HttpBodyAttemptOrigin (:opaque)))

;: Framing consumes the pending retry and leaves only the challenge record.
(defenum RetrySlot
  (PendingMaterial RetryMaterial)
  (SpentMaterial))

;: Own one retry and the challenge metadata used for provider selection.
(defstruct ApprovedHead
  (metadata ChallengeMetadata (:opaque))
  (retry RetrySlot (:opaque)))

;: The provider and credential framer share this immutable selection input.
(define (approved-metadata [request : (& r ApprovedHead)]) : (&
    r
    ChallengeMetadata)
  (& request.metadata))

;: Move the parsed challenges into the session history after provider selection.
(define (into-history [request : ApprovedHead]) : auth.HttpAuthChallenges
  request.metadata.challenges)

;: Return the prepared request or the reason replay, header capacity, or target
;: approval failed.
(defenum ApprovedResult
  (:must-use)
  (Approved ApprovedHead)
  (BadChallenges)
  (HeaderLimit)
  (ReplayRequired)
  (UnapprovedTarget))

;: Check the redirect planner's proof and the public origin and target fields.
(define (approved-redirect? [plan : (& plan redirect.HttpRedirectExchange)]) : bool
  (let
    [origin (url.http-url-origin (& plan.request.url))]
    [target-text (url.http-url-request-target (& plan.request.url))]
    (and
      (redirect.redirect-approval-matches? plan)
      (url.http-origin-eq? (& origin) (& plan.origin))
      (same-bytes?
        (byte_buf.str-as-bytes (& target-text))
        (http.request-target-bytes (& plan.target))))))

;: Any preservation of a fixed nonzero or chunked body requires replay.
(define (needs-replay? [plan : (& http.HttpRequestBodyPlan)]) : bool
  (match plan
    [(or (HttpRequestPlanNone) (HttpRequestPlanFixed 0)) false]
    [_ true]))

;: A proxy challenge is unsupported by the direct-origin driver.
(define (proxy-response? [head : (& http.HttpResponseHead)]) : bool
  (let
    [name : String "proxy-authenticate"]
    (or
      (= head.status.code 407)
      (>=
        (http.headers-find (& head.headers) (byte_buf.str-as-bytes (& name)))
        0))))

;: Match retry metadata against the actual sent plan and factory provenance.
(define (retry-action-matches?
  [plan : (& http.HttpRequestBodyPlan)]
  [action : (& redirect.HttpRedirectBodyAction)]
  [origin : source.HttpBodyAttemptOrigin]) : bool
  (match plan
    [(HttpRequestPlanNone)
      (match action
        [(or (HttpRedirectBodyNone) (HttpRedirectBodyDrop)) true]
        [_ false])]
    [(HttpRequestPlanFixed 0)
      (match action
        [(HttpRedirectBodyEmptyFixed) true]
        [_ false])]
    [_
      (match action
        [(HttpRedirectBodyReplay expected)
          (source.body-attempt-origins-eq?
            (source.HttpBodyFactoryAttempt expected)
            origin)]
        [_ false])]))

;: Validate the challenged attempt and rebuild a retry from the checked public fields.
(define (approved-head
  [request : (& r redirect.HttpRedirectRequest)]
  [response : (& response exchange.HttpExchangeBody)]
  [action : (& redirect.HttpRedirectBodyAction)]
  [parser : auth.HttpAuthLimits]
  [limits : exchange.HttpExchangeLimits]
  [mode : exchange.HttpExchangeRequestMode]) : ApprovedResult
  (let
    [head : (& response http.HttpResponseHead)
      (exchange.exchange-response-head response)]
    (unless
      (and
        (= head.status.code 401)
        (not (proxy-response? head))
        (exchange.response-matches? response request))
      (return (UnapprovedTarget))))
  (let
    [sent-plan : (& response http.HttpRequestBodyPlan)
      (exchange.response-request-plan response)]
    [source-origin (exchange.response-source-origin response)]
    (when
      (and
        (or (needs-replay? sent-plan) (needs-replay? (& request.body-plan)))
        (match source-origin
          [(HttpBodyIndependentAttempt) true]
          [_ false]))
      (return (ReplayRequired)))
    (unless
      (and
        (redirect.same-body-plan? sent-plan (& request.body-plan))
        (retry-action-matches? sent-plan action source-origin))
      (return (UnapprovedTarget)))
    (let
      [headers : (& r http.HttpHeaders)
        (redirect.redirect-request-headers request)]
      (unless
        (and (> headers.len 0) (<= headers.len (array-length headers.slots)))
        (return (UnapprovedTarget)))
      (when (> headers.len limits.head.max-fields) (return (HeaderLimit)))
      (let
        [upload?
          (match (& mode)
            [(ExchangeUpload _ _) true]
            [_ false])]
        (match (exchange.prepare-url-request
          (http.HttpMethod
            (byte_buf.from-bytes (http.method-bytes (& request.method))))
          (& request.url)
          (http.clone-http-headers headers)
          limits
          (exchange.response-trailer-policy response)
          mode)
          [(HttpPrepared prepared)
            (let
              [plan (exchange.prepared-request-plan (& prepared))]
              (unless
                (redirect.same-body-plan? plan sent-plan)
                (return (UnapprovedTarget)))
              ;; Count the fields actually emitted. Framing may be synthesized.
              (let
                [count : i64
                  (match plan
                    [(HttpRequestPlanNone) 0]
                    [(HttpRequestPlanFixed _) 1]
                    [(HttpRequestPlanChunked _ names)
                      (if (> names.len 0)
                        2
                        1)])]
                (for [index (iterator.range 0 headers.len)]
                  (let
                    [field (http.headers-ref headers index)]
                    (unless
                      (codec.request-field-replaced? (& field.name))
                      (+= count 1))))
                (when (>= count limits.head.max-fields) (return (HeaderLimit))))
              (Approved
                (ApprovedHead
                  (ChallengeMetadata
                    (url.http-url-origin (& request.url))
                    (byte_buf.from-bytes (http.method-bytes (& request.method)))
                    (byte_buf.from-string
                      (url.http-url-request-target (& request.url)))
                    (deref action)
                    (match (auth.parse-challenges
                      (exchange.exchange-response-head response)
                      parser)
                      [(OkHttpAuthParse list)
                        (when
                          (= (auth.challenge-count (& list)) 0)
                          (return (BadChallenges)))
                        list]
                      [_ (return (BadChallenges))]))
                  (PendingMaterial
                    (RetryMaterial
                      prepared
                      (url.http-url-identity-key (& request.url))
                      limits.io-bytes
                      limits.head
                      upload?
                      (match (& mode)
                        [(ExchangeEmptyFixed)
                          (source.HttpBodyIndependentAttempt)]
                        [_ source-origin]))))))]
          [_ (UnapprovedTarget)])))))

;: Own the complete sensitive request head and the response-decoding state for
;: its destination. Dropping the frame wipes its wire bytes.
(defstruct AuthFrame
  (:cleanup wipe-frame)
  (bytes secret.SecretBytes (:opaque) (:owned))
  (destination String (:opaque))
  (io-bytes i64 (:opaque))
  (prepared exchange.HttpPreparedExchange (:opaque))
  (upload? bool (:opaque))
  (source-origin source.HttpBodyAttemptOrigin (:opaque)))

;: Transfer a ready frame or report a scope, syntax, or size failure before
;: opening a transport.
(defenum FrameResult
  (:must-use)
  (:cleanup drop-frame-result)
  (FrameReady AuthFrame (:owned))
  (InvalidCredential)
  (CredentialScope)
  (CredentialLimit))

;: Build only from validated wire and a checked selection. The caller has
;: reserved one header slot. Both the entire frame and the value are capped.
(define (build-frame
  [input : OriginCredential]
  [request : (&mut r ApprovedHead)]
  [cap : i64]) : FrameResult
  (with
    ([choice input close-credential])
    (unless
      (and
        (string.eq
          (url.http-origin-key (& request.metadata.origin))
          choice.origin)
        (>= choice.challenge 0)
        (<
          choice.challenge
          (auth.challenge-count (& request.metadata.challenges))))
      (return (CredentialScope)))
    (let
      [item : (& r auth.HttpAuthChallenge)
        (auth.challenge-ref (& request.metadata.challenges) choice.challenge)]
      [size : i64 (secret.bytes-length (& choice.value))]
      [material
        (match (replace! request.retry (SpentMaterial))
          [(PendingMaterial ready) ready]
          [_ (return (CredentialScope))])]
      [wire (exchange.prepared-wire (& material.prepared))]
      [limits (& material.limits)]
      [wire-size : i64 (byte_buf.bytes-length wire)]
      (unless (realm-matches? (& choice) item) (return (CredentialScope)))
      (when (<= size 0) (return (InvalidCredential)))
      (unless
        (and
          (<= size cap)
          (<= size limits.max-value-bytes)
          (>= limits.max-name-bytes 13)
          (<= size (- limits.max-line-bytes 15))
          (<= (+ size 17) (- limits.max-total-bytes wire-size))
          (<= (+ size 17) (- (secret.max-capacity) wire-size)))
        (return (CredentialLimit)))
      (match (unsafe
        (secret.bytes-read-pointer (& choice.value) 0 size))
        [(SecretReadOk ptr)
          (match (unsafe
            (check-credential ptr size (byte_buf.as-bytes (& item.scheme))))
            [(SyntaxOk) unit]
            [(SyntaxError) (return (InvalidCredential))]
            [(ParameterLimit) (return (CredentialLimit))])]
        [_ (return (InvalidCredential))])
      (let
        [prefix
          (byte_buf.append-string
            (byte_buf.from-bytes
              (byte_buf.bytes-slice-view wire 0 (- wire-size 2)))
            "Authorization: ")]
        [start : i64 (byte_buf.len (& prefix))]
        [end : i64 (+ start size)]
        [tail : String "\r\n\r\n"]
        (match (secret.bytes-from-bytes
          (byte_buf.as-bytes (& prefix))
          (+ end 4))
          [(SecretBytesOk frame)
            (match (secret.bytes-copy-range!
              (& choice.value)
              0
              (&mut frame)
              start
              size)
              [(SecretErr _)
                (secret.close-bytes frame)
                (return (InvalidCredential))]
              [_ unit])
            (match (secret.bytes-from-bytes (byte_buf.str-as-bytes (& tail)) 4)
              [(SecretBytesOk suffix)
                (let
                  [status
                    (secret.bytes-copy-range! (& suffix) 0 (&mut frame) end 4)]
                  (secret.close-bytes suffix)
                  (match status
                    [(SecretOk)
                      (FrameReady
                        (AuthFrame
                          frame
                          material.destination
                          material.io-bytes
                          material.prepared
                          material.upload?
                          material.source-origin))]
                    [_
                      (secret.close-bytes frame)
                      (InvalidCredential)]))]
              [_
                (secret.close-bytes frame)
                (InvalidCredential)])]
          [_ (InvalidCredential)])))))

;: Only the sender can grant this borrow. A transport's native write may
;: access precisely the current offer. No safe API extracts its backing owner.
(defstruct SensitiveOffer
  (:lifetimes r)
  (frame (& r secret.SecretBytes) (:opaque))
  (offset i64 (:opaque))
  (count i64 (:opaque)))

;: The immediate native sink is trusted to consume this range synchronously
;: without retaining the pointer. Safe code cannot call or take this adapter.
(unsafe
  (define (emit-offer
    [offer : (& offer (SensitiveOffer r))]
    [context : i64]
    [sink : (-> i64 (Ptr u8) i64 exchange.HttpExchangeIo)]) : exchange.HttpExchangeIo
    (match (unsafe
      (secret.bytes-read-pointer offer.frame offer.offset offer.count))
      [(SecretReadOk ptr) (sink context ptr offer.count)]
      [_ (exchange.HttpExchangeTerminal (body.HttpBodyIoFailure))])))

;: The sensitive writer of a transport: a trusted callback paired with its
;: transport context, or the connection's own TCP or TLS stream.
(defenum AuthWriter
  (AuthWriterCallback
    i64
    (-> i64 (& offer (SensitiveOffer frame)) i64 i64 exchange.HttpExchangeIo))
  (AuthWriterNative))

;: Trusted fresh transport. The opener attests to the exact canonical URL
;: identity it connected for. The dedicated writer handles only a synchronous
;: checked range and retains neither the owner nor a raw pointer.
(defstruct AuthTransport
  (:cleanup close-transport)
  (destination String (:opaque))
  (connection exchange.HttpExchangeConnection (:opaque) (:owned))
  (writer AuthWriter (:opaque)))

;: Bind a fresh adapter and its sensitive writer to the canonical destination
;: identity attested by the opener.
(define (bind-transport
  [destination : String]
  [context : i64]
  [read : (-> i64 (&mut buffer bytes) exchange.HttpExchangeIo)]
  [write : (-> i64 (& buffer bytes) exchange.HttpExchangeIo)]
  [close : (-> i64 unit)]
  [transport : body.HttpBodyTransport]
  [writer
    : (-> i64 (& offer (SensitiveOffer frame)) i64 i64 exchange.HttpExchangeIo)]) : AuthTransport
  (AuthTransport
    destination
    (exchange.exchange-open
      (exchange.exchange-adapter context read write close transport))
    (AuthWriterCallback context writer)))

;: Bind a fresh TCP or TLS connection that the opener attests was opened for
;: `destination`. The connection's own stream writes the sensitive head, so the
;: caller is trusted to derive `destination` from the connection's dialed
;: identity: a safe caller could bind a socket it controls to a recomputed
;: frame destination and receive the credential.
(unsafe
  (define (bind-connection
    [destination : String]
    [connection : exchange.HttpExchangeConnection]) : AuthTransport
    (AuthTransport destination connection (AuthWriterNative))))

;: Transfer ownership of the fresh bound transport, or report that opening it
;: failed.
(defenum OpenResult
  (:must-use)
  (:cleanup drop-open)
  (Opened AuthTransport (:owned))
  (OpenFailed))

;: An owned public head exchange or the reason the fresh open failed.
(defenum PublicStart
  (:must-use)
  (:cleanup drop-public-start)
  (PublicPending exchange.HttpExchangePending (:owned))
  (PublicFailed AuthFailure))

;: Adopt a fresh bound transport for a public request after checking the
;: opener's destination attestation.
(define (begin-public
  [opened : OpenResult]
  [prepared : exchange.HttpPreparedExchange]) : PublicStart
  (match opened
    [(OpenFailed) (PublicFailed (TransportFailure))]
    [(Opened transport)
      (unless
        (exchange.prepared-destination-matches?
          (& prepared)
          (& transport.destination))
        (close-transport transport)
        (return (PublicFailed (TargetMismatch))))
      (PublicPending (exchange.begin-prepared transport.connection prepared))]))

;: Identify a terminal origin-auth failure using a fixed category safe to
;: include in diagnostics.
(defenum AuthFailure
  (InvalidLimits)
  (TargetMismatch)
  (BodyReplayRequired)
  (ProxyUnsupported)
  (AttemptsExhausted)
  (RepeatedChallenges)
  (MalformedChallenges)
  (Declined)
  (ProviderFailure)
  (ScopeMismatch)
  (InvalidValue)
  (ValueTooLarge)
  (Cancelled)
  (Expired)
  (BudgetExhausted)
  (TransportFailure))

;: The stable token of a failure category for events, logs and client errors.
(define (failure-reason [failure : AuthFailure]) : String
  (match failure
    [(InvalidLimits) "invalid-limits"]
    [(TargetMismatch) "target-mismatch"]
    [(BodyReplayRequired) "body-replay-required"]
    [(ProxyUnsupported) "proxy-unsupported"]
    [(AttemptsExhausted) "attempts-exhausted"]
    [(RepeatedChallenges) "repeated-challenges"]
    [(MalformedChallenges) "malformed-challenges"]
    [(Declined) "declined"]
    [(ProviderFailure) "provider-failure"]
    [(ScopeMismatch) "scope-mismatch"]
    [(InvalidValue) "invalid-value"]
    [(ValueTooLarge) "value-too-large"]
    [(Cancelled) "cancelled"]
    [(Expired) "expired"]
    [(BudgetExhausted) "budget-exhausted"]
    [(TransportFailure) "transport-failure"]))

;: Preserve adapter interruptions across both stages of an authenticated send.
(define (transport-failure [signal : body.HttpBodyTerminalSignal]) : AuthFailure
  (match signal
    [(HttpBodyCancelled) (Cancelled)]
    [(HttpBodyTimeout) (Expired)]
    [_ (TransportFailure)]))

;: Transfer the final response head and body from one fresh exchange, or its
;: redacted failure.
(defenum Round
  (:must-use)
  (:cleanup drop-round)
  (RoundResponse exchange.HttpExchangeBody (:owned))
  (RoundFailed AuthFailure))

;: Advance a pending or informational response by one controlled head step and
;: pass through terminal results.
(define (advance-response
  [step : exchange.HttpExchangeHeadStep]
  [control : exchange.HttpExchangeControl]) : exchange.HttpExchangeHeadStep
  (match step
    [(HttpExchangeHeadPending _ next)
      (exchange.exchange-head-step next control)]
    [(HttpExchangeInformational _ next)
      (exchange.exchange-head-step next control)]
    [(HttpExchangeResponse body) (exchange.HttpExchangeResponse body)]
    [(HttpExchangeHeadFailed error) (exchange.HttpExchangeHeadFailed error)]))

;: Where a frame is written: a trusted callback with its context, or an
;: attested TCP or TLS connection, idle or owned by a pending upload, that
;: the write owns and hands back.
(defenum FrameSink
  (:lifetimes input)
  (:cleanup drop-frame-sink)
  (SinkCallback
    i64
    (-> i64 (& offer (SensitiveOffer frame)) i64 i64 exchange.HttpExchangeIo))
  (SinkNative (exchange.HttpSecretSink input) (:owned)))

;: An attested sensitive head was fully accepted, or its send ended early.
;: Either way the sink is handed back.
(defenum FrameSent
  (:must-use)
  (:lifetimes input)
  (:cleanup drop-frame-sent)
  (FrameAccepted i64 (FrameSink input) (:owned))
  (FrameWriteFailed AuthFailure (FrameSink input) (:owned)))

;: The idle connection a native sink handed back, if it holds one.
(defenum IdleSink
  (:cleanup drop-idle-sink)
  (IdleConnection exchange.HttpExchangeConnection (:owned))
  (NoIdleConnection))

;: Take the idle connection out of a sink and close anything else.
(define (into-idle [sink : (FrameSink input)]) : IdleSink
  (match sink
    [(SinkNative native)
      (match native
        [(SecretSinkIdle connection) (IdleConnection connection)]
        [(SecretSinkUpload pending)
          (exchange.exchange-abandon-source pending)
          (NoIdleConnection)])]
    [(SinkCallback _ _) (NoIdleConnection)]))

;: The pending upload a native sink handed back, if it holds one.
(defenum UploadSink
  (:lifetimes input)
  (:cleanup drop-upload-sink)
  (UploadPending (exchange.HttpExchangeSourcePending input) (:owned))
  (NoUpload))

;: Take the pending upload out of a sink and close anything else.
(define (into-upload [sink : (FrameSink input)]) : (UploadSink input)
  (match sink
    [(SinkNative native)
      (match native
        [(SecretSinkUpload pending) (UploadPending pending)]
        [(SecretSinkIdle connection)
          (exchange.exchange-close connection)
          (NoUpload)])]
    [(SinkCallback _ _) (NoUpload)]))

;: Write bounded offers from the cleanup-owned frame and wipe on every exit,
;: including a failed or partial write.
(define (write-frame
  [material : secret.SecretBytes]
  [target : (FrameSink input)]
  [io-bytes : i64]
  [control-poll
    : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [fuel : (&mut i64)]) : (FrameSent input)
  (with
    ([frame material secret.close-bytes])
    (let
      [sink : (FrameSink input) target]
      [size (secret.bytes-length (& frame))]
      [offset : i64 0]
      [interest : exchange.HttpExchangeInterest (exchange.HttpExchangeAdvance)]
      (while (< offset size)
        (when
          (<= (deref fuel) 0)
          (return (FrameWriteFailed (BudgetExhausted) sink)))
        (set! (deref fuel) (- (deref fuel) 1))
        (match (control-poll interest)
          [(HttpExchangeCancel) (return (FrameWriteFailed (Cancelled) sink))]
          [(HttpExchangeTimeout) (return (FrameWriteFailed (Expired) sink))]
          [_ unit])
        (let
          [offered (math.i64-min (- size offset) io-bytes)]
          [io : exchange.HttpExchangeIo (exchange.HttpExchangeWouldBlock)]
          (unless
            (> offered 0)
            (return (FrameWriteFailed (InvalidLimits) sink)))
          (set!
            sink
            (match sink
              [(SinkCallback context emit)
                (let
                  [offer : (SensitiveOffer frame)
                    (SensitiveOffer (& frame) offset offered)]
                  (set! io (emit context (& offer) offset offered))
                  (SinkCallback context emit))]
              [(SinkNative native)
                ;; send-frame or begin-source attested the connection's
                ;; destination before this write, no head byte preceded it,
                ;; and the range lies inside the live frame.
                (let
                  [step
                    (unsafe
                      (exchange.write-secret-once!
                        native
                        (& frame)
                        offset
                        offered))]
                  (set! io step.io)
                  (SinkNative step.sink))]))
          (match io
            [(HttpExchangeProgress n)
              (unless
                (exchange.valid-progress? n offered)
                (return (FrameWriteFailed (TransportFailure) sink)))
              (+= offset n)
              (set! interest (exchange.HttpExchangeAdvance))]
            [(HttpExchangeWouldBlock)
              (set! interest (exchange.HttpExchangeWritable))]
            [(HttpExchangeTerminal signal)
              (return (FrameWriteFailed (transport-failure signal) sink))])))
      (FrameAccepted offset sink))))

;: Consume the frame and transport together. The same attested connection
;: receives the response after the head's last byte is accepted.
(define (send-frame
  [input : AuthFrame]
  [transport : AuthTransport]
  [control-poll
    : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [fuel : (&mut i64)]) : Round
  (unless
    (string.eq input.destination transport.destination)
    (wipe-frame input)
    (close-transport transport)
    (return (RoundFailed (TargetMismatch))))
  (when
    (or
      input.upload?
      (match input.source-origin
        [(HttpBodyIndependentAttempt) false]
        [_ true]))
    (wipe-frame input)
    (close-transport transport)
    (return (RoundFailed (BodyReplayRequired))))
  (match transport.writer
    [(AuthWriterCallback context emit)
      (match (write-frame
        input.bytes
        (SinkCallback context emit)
        input.io-bytes
        control-poll
        fuel)
        [(FrameWriteFailed reason sink)
          (drop-frame-sink sink)
          (close-transport transport)
          (RoundFailed reason)]
        [(FrameAccepted size sink)
          (drop-frame-sink sink)
          (receive-response
            (unsafe
              (exchange.receive-after-send
                (exchange.begin-prepared transport.connection input.prepared)
                size))
            control-poll
            fuel)])]
    [(AuthWriterNative)
      (match (write-frame
        input.bytes
        (SinkNative (exchange.SecretSinkIdle transport.connection))
        input.io-bytes
        control-poll
        fuel)
        [(FrameAccepted size sink)
          (match (into-idle sink)
            [(IdleConnection connection)
              (receive-response
                (unsafe
                  (exchange.receive-after-send
                    (exchange.begin-prepared connection input.prepared)
                    size))
                control-poll
                fuel)]
            [(NoIdleConnection) (RoundFailed (TransportFailure))])]
        [(FrameWriteFailed reason sink)
          ;; Dropping the sink closes the connection after a partial write.
          (drop-frame-sink sink)
          (RoundFailed reason)])]))

;: Spend one operation per pending head step, poll the indicated readiness
;: interest, and return the final response body to its caller.
(define (receive-response
  [step : exchange.HttpExchangeHeadStep]
  [control-poll
    : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [fuel : (&mut i64)]) : Round
  (while (match (& step)
    [(or (HttpExchangeHeadPending _ _) (HttpExchangeInformational _ _)) true]
    [_ false])
    (when
      (<= (deref fuel) 0)
      (exchange.exchange-drop-head-step step)
      (return (RoundFailed (BudgetExhausted))))
    (set! (deref fuel) (- (deref fuel) 1))
    (let
      [interest
        (match (& step)
          [(HttpExchangeHeadPending hint _) hint]
          [_ (exchange.HttpExchangeAdvance)])]
      [control (control-poll interest)]
      (match control
        [(HttpExchangeCancel)
          (exchange.exchange-drop-head-step step)
          (return (RoundFailed (Cancelled)))]
        [(HttpExchangeTimeout)
          (exchange.exchange-drop-head-step step)
          (return (RoundFailed (Expired)))]
        [_ unit])
      (set! step (advance-response step control))))
  (match step
    [(HttpExchangeResponse body)
      (match (control-poll (exchange.HttpExchangeAdvance))
        [(HttpExchangeTimeout)
          (exchange.exchange-abandon-body body)
          (RoundFailed (Expired))]
        [(HttpExchangeCancel)
          (exchange.exchange-abandon-body body)
          (RoundFailed (Cancelled))]
        [_ (RoundResponse body)])]
    [(HttpExchangeHeadPending _ next)
      (exchange.exchange-abandon-head next)
      (RoundFailed (TransportFailure))]
    [(HttpExchangeInformational _ next)
      (exchange.exchange-abandon-head next)
      (RoundFailed (TransportFailure))]
    [(HttpExchangeHeadFailed error)
      (RoundFailed
        (match error.cause
          [(HttpExchangeTransport signal) (transport-failure signal)]
          [_ (TransportFailure)]))]))

;: A source attempt still needs stepping, or ended before transport I/O.
(defenum SourceStart
  (:must-use)
  (:lifetimes input)
  (:cleanup drop-source-start)
  (SourcePending (exchange.HttpExchangeSourcePending input) (:owned))
  (SourceStartFailed AuthFailure exchange.HttpExchangeSourceReport)
  (SourceStartRejected
    exchange.HttpExchangeRejection
    exchange.HttpExchangeSourceReport))

;: Attest the transport destination and validate the source before any write.
(define (begin-source
  [transport : AuthTransport]
  [prepared : exchange.HttpPreparedExchange]
  [attempt : (source.HttpBodySource input)]) : (SourceStart input)
  (unless
    (exchange.prepared-destination-matches?
      (& prepared)
      (& transport.destination))
    (close-transport transport)
    (return
      (SourceStartFailed
        (TargetMismatch)
        (exchange.retire-unadmitted-source attempt))))
  (match (exchange.begin-prepared-source transport.connection prepared attempt)
    [(HttpExchangeSourceStarted pending) (SourcePending pending)]
    [(HttpExchangeSourceRejected reason report connection)
      (exchange.exchange-close connection)
      (SourceStartRejected reason report)]))

;: The exchange driver transfers the unread final response and source report.
(defenum SourceRound
  (:must-use)
  (:cleanup drop-source-round)
  (SourceResponse
    exchange.HttpExchangeBody
    (:owned)
    exchange.HttpExchangeSourceReport)
  (SourceRejected
    exchange.HttpExchangeRejection
    exchange.HttpExchangeSourceReport)
  (SourceUploadFailed
    exchange.HttpExchangeError
    exchange.HttpExchangeSourceReport)
  (SourceOpenFailed AuthFailure exchange.HttpExchangeSourceReport)
  (SourceInterrupted AuthFailure exchange.HttpExchangeSourceReport)
  (SourceFailed AuthFailure))

;: Advance one live source exchange and pass through terminal ownership.
(define (advance-source
  [step : (exchange.HttpExchangeSourceStep input)]
  [control : exchange.HttpExchangeControl]) : (exchange.HttpExchangeSourceStep
    input)
  (match step
    [(HttpExchangeSourcePendingStep _ next)
      (exchange.exchange-source-step next control)]
    [(HttpExchangeSourceInformational _ next)
      (exchange.exchange-source-step next control)]
    [(HttpExchangeSourceResponse stream report)
      (exchange.HttpExchangeSourceResponse stream report)]
    [(HttpExchangeSourceFailed error report)
      (exchange.HttpExchangeSourceFailed error report)]))

;: Retire an admitted source through the driver so its close result survives
;: cancellation, deadline expiry, or rejection of the sensitive head.
(define (interrupt-source
  [step : (exchange.HttpExchangeSourceStep input)]
  [reason : AuthFailure]) : SourceRound
  (match (advance-source step (exchange.HttpExchangeCancel))
    [(HttpExchangeSourceFailed _ report) (SourceInterrupted reason report)]
    [(HttpExchangeSourceResponse stream report)
      (exchange.exchange-abandon-body stream)
      (SourceInterrupted reason report)]
    [(HttpExchangeSourcePendingStep _ next)
      (exchange.exchange-abandon-source next)
      (SourceFailed reason)]
    [(HttpExchangeSourceInformational _ next)
      (exchange.exchange-abandon-source next)
      (SourceFailed reason)]))

;: Step the production source driver under the same budget as public and
;: sensitive request heads.
(define (receive-source
  [step : (exchange.HttpExchangeSourceStep input)]
  [control-poll
    : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [fuel : (&mut i64)]) : SourceRound
  (while (match (& step)
    [(or (HttpExchangeSourcePendingStep _ _)
         (HttpExchangeSourceInformational _ _))
      true]
    [_ false])
    (when
      (<= (deref fuel) 0)
      (return (interrupt-source step (BudgetExhausted))))
    (let
      [interest
        (match (& step)
          [(HttpExchangeSourcePendingStep hint _) hint]
          [_ (exchange.HttpExchangeAdvance)])]
      [control (control-poll interest)]
      (set! (deref fuel) (- (deref fuel) 1))
      (match control
        [(HttpExchangeCancel) (return (interrupt-source step (Cancelled)))]
        [(HttpExchangeTimeout) (return (interrupt-source step (Expired)))]
        [_ unit])
      (set! step (advance-source step control))))
  (match step
    [(HttpExchangeSourceResponse stream report)
      (match (control-poll (exchange.HttpExchangeAdvance))
        [(HttpExchangeTimeout)
          (exchange.exchange-abandon-body stream)
          (SourceInterrupted (Expired) report)]
        [(HttpExchangeCancel)
          (exchange.exchange-abandon-body stream)
          (SourceInterrupted (Cancelled) report)]
        [_ (SourceResponse stream report)])]
    [(HttpExchangeSourceFailed error report) (SourceUploadFailed error report)]
    [(HttpExchangeSourcePendingStep _ next)
      (exchange.exchange-abandon-source next)
      (SourceFailed (TransportFailure))]
    [(HttpExchangeSourceInformational _ next)
      (exchange.exchange-abandon-source next)
      (SourceFailed (TransportFailure))]))

;: Send one checked public upload on the attested transport.
(define (send-public-source
  [opened : OpenResult]
  [prepared : exchange.HttpPreparedExchange]
  [attempt : (source.HttpBodySource input)]
  [control-poll
    : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [fuel : (&mut i64)]) : SourceRound
  (match opened
    [(OpenFailed)
      (SourceOpenFailed
        (TransportFailure)
        (exchange.retire-unadmitted-source attempt))]
    [(Opened transport)
      (match (begin-source transport prepared attempt)
        [(SourceStartFailed reason report) (SourceOpenFailed reason report)]
        [(SourceStartRejected reason report) (SourceRejected reason report)]
        [(SourcePending pending)
          (receive-source
            (exchange.HttpExchangeSourcePendingStep
              (exchange.HttpExchangeAdvance)
              pending)
            control-poll
            fuel)])]))

;: Adopt a fresh source before sending the checked sensitive head. The
;: pending upload owns the same attested connection throughout the send.
(define (send-source-frame
  [input : AuthFrame]
  [opened : OpenResult]
  [attempt : (source.HttpBodySource input)]
  [control-poll
    : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [fuel : (&mut i64)]) : SourceRound
  (unless
    (source.body-attempt-origins-eq?
      input.source-origin
      (source.body-source-origin (& attempt)))
    (wipe-frame input)
    (match opened
      [(Opened transport) (close-transport transport)]
      [(OpenFailed) unit])
    (return
      (SourceOpenFailed
        (TargetMismatch)
        (exchange.retire-unadmitted-source attempt))))
  (match opened
    [(OpenFailed)
      (wipe-frame input)
      (SourceOpenFailed
        (TransportFailure)
        (exchange.retire-unadmitted-source attempt))]
    [(Opened transport)
      (let
        [writer transport.writer]
        [frame input.bytes]
        [io-bytes input.io-bytes]
        (match (begin-source transport input.prepared attempt)
          [(SourceStartFailed reason report)
            (secret.close-bytes frame)
            (SourceOpenFailed reason report)]
          [(SourceStartRejected reason report)
            (secret.close-bytes frame)
            (SourceRejected reason report)]
          [(SourcePending pending)
            ;; begin-source checked the destination and adopted the actual
            ;; connection before the writer accepts this exact frame.
            (match writer
              [(AuthWriterCallback context emit)
                (match (write-frame
                  frame
                  (SinkCallback context emit)
                  io-bytes
                  control-poll
                  fuel)
                  [(FrameWriteFailed reason sink)
                    (drop-frame-sink sink)
                    (interrupt-source
                      (exchange.HttpExchangeSourcePendingStep
                        (exchange.HttpExchangeAdvance)
                        pending)
                      reason)]
                  [(FrameAccepted size sink)
                    (drop-frame-sink sink)
                    (receive-source
                      (unsafe
                        (exchange.receive-after-source-send pending size))
                      control-poll
                      fuel)])]
              [(AuthWriterNative)
                (match (write-frame
                  frame
                  (SinkNative (exchange.SecretSinkUpload pending))
                  io-bytes
                  control-poll
                  fuel)
                  [(FrameWriteFailed reason sink)
                    (match (into-upload sink)
                      [(UploadPending owned)
                        (interrupt-source
                          (exchange.HttpExchangeSourcePendingStep
                            (exchange.HttpExchangeAdvance)
                            owned)
                          reason)]
                      [(NoUpload) (SourceFailed reason)])]
                  [(FrameAccepted size sink)
                    (match (into-upload sink)
                      [(UploadPending owned)
                        (receive-source
                          (unsafe
                            (exchange.receive-after-source-send owned size))
                          control-poll
                          fuel)]
                      [(NoUpload) (SourceFailed (TransportFailure))])])])]))]))