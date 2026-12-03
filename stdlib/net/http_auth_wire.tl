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
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_trailer_policy as policy)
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

;: Retain a validated bodyless request together with its canonical destination
;: and the limits used to prepare it.
(defstruct ApprovedHead
  (prepared exchange.HttpPreparedExchange (:opaque))
  (origin url.HttpOrigin (:opaque))
  (destination String (:opaque))
  (io-bytes i64 (:opaque))
  (limits http.HttpHeadLimits (:opaque)))

;: Return the prepared request or the reason replay, header capacity, or target
;: approval failed.
(defenum ApprovedResult
  (Approved ApprovedHead)
  (HeaderLimit)
  (ReplayRequired)
  (UnapprovedTarget))

;: Re-derive authority and target from the planner URL. Revalidate the
;: checked fields, including Host, rather than trusting cached serialized bytes.
(define (approved-head
  [plan : (& plan redirect.HttpRedirectExchange)]
  [sent-framing : exchange.HttpExchangeRequestFraming]
  [limits : exchange.HttpExchangeLimits]
  [trailers : policy.HttpTrailerPolicy]) : ApprovedResult
  (let
    [retry-framing (exchange.request-framing (& plan.request.body-plan))]
    (when
      (or
        (= sent-framing (exchange.ExchangeFramingRequiresReplay))
        (= retry-framing (exchange.ExchangeFramingRequiresReplay)))
      (return (ReplayRequired)))
    (unless
      (and
        (= sent-framing retry-framing)
        (redirect.redirect-approval-matches? plan))
      (return (UnapprovedTarget))))
  (let
    [origin (url.http-url-origin (& plan.request.url))]
    [target-text (url.http-url-request-target (& plan.request.url))]
    [headers : (& plan http.HttpHeaders)
      (redirect.redirect-request-headers (& plan.request))]
    (unless
      (and
        (url.http-origin-eq? (& origin) (& plan.origin))
        (same-bytes?
          (byte_buf.str-as-bytes (& target-text))
          (http.request-target-bytes (& plan.target)))
        (> headers.len 0)
        (<= headers.len (array-length headers.slots)))
      (return (UnapprovedTarget)))
    (when (>= headers.len limits.head.max-fields) (return (HeaderLimit)))
    (match (exchange.prepare-url-request
      (http.HttpMethod
        (byte_buf.from-bytes (http.method-bytes (& plan.request.method))))
      (& plan.request.url)
      (http.clone-http-headers headers)
      limits
      trailers
      (match plan.request.body-plan
        [(HttpRequestPlanFixed 0) (exchange.ExchangeEmptyFixed)]
        [_ (exchange.ExchangeBodyless)]))
      [(HttpPrepared prepared)
        (unless
          (exchange.prepared-framing-matches? (& prepared) sent-framing)
          (return (UnapprovedTarget)))
        (Approved
          (ApprovedHead
            prepared
            origin
            (url.http-url-identity-key (& plan.request.url))
            limits.io-bytes
            limits.head))]
      [_ (UnapprovedTarget)])))

;: Own the complete sensitive request head and the response-decoding state for
;: its destination. Dropping the frame wipes its wire bytes.
(defstruct AuthFrame
  (:cleanup wipe-frame)
  (bytes secret.SecretBytes (:opaque) (:owned))
  (destination String (:opaque))
  (io-bytes i64 (:opaque))
  (prepared exchange.HttpPreparedExchange (:opaque)))

;: Transfer a ready frame or report a scope, syntax, or size failure before
;: opening a transport.
(defenum FrameResult
  (:cleanup drop-frame-result)
  (FrameReady AuthFrame (:owned))
  (InvalidCredential)
  (CredentialScope)
  (CredentialLimit))

;: Build only from validated wire and a checked selection. The caller has
;: reserved one header slot. Both the entire frame and the value are capped.
(define (build-frame
  [input : OriginCredential]
  [list : (& list auth.HttpAuthChallenges)]
  [request : ApprovedHead]
  [cap : i64]) : FrameResult
  (with
    ([choice input close-credential])
    (unless
      (and
        (string.eq (url.http-origin-key (& request.origin)) choice.origin)
        (>= choice.challenge 0)
        (< choice.challenge (auth.challenge-count list)))
      (return (CredentialScope)))
    (let
      [item : (& list auth.HttpAuthChallenge)
        (auth.challenge-ref list choice.challenge)]
      [size : i64 (secret.bytes-length (& choice.value))]
      [wire : (& request bytes) (exchange.prepared-wire (& request.prepared))]
      [limits : (& request http.HttpHeadLimits) (& request.limits)]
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
                          request.destination
                          request.io-bytes
                          request.prepared))]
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

;: Trusted fresh transport. The opener attests to the exact canonical URL
;: identity it connected for. The dedicated writer handles only a synchronous
;: checked range and retains neither the owner nor a raw pointer.
(defstruct AuthTransport
  (:cleanup close-transport)
  (destination String (:opaque))
  (connection exchange.HttpExchangeConnection (:opaque) (:owned))
  (context i64 (:opaque))
  (write
    (-> i64 (& offer (SensitiveOffer frame)) i64 i64 exchange.HttpExchangeIo)
    (:opaque)))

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
    context
    writer))

;: Transfer ownership of the fresh bound transport, or report that opening it
;: failed.
(defenum OpenResult
  (:cleanup drop-open)
  (Opened AuthTransport (:owned))
  (OpenFailed))

;: An owned public head exchange or the reason the fresh open failed.
(defenum PublicStart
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

;: Preserve adapter interruptions across both stages of an authenticated send.
(define (transport-failure [signal : body.HttpBodyTerminalSignal]) : AuthFailure
  (match signal
    [(HttpBodyCancelled) (Cancelled)]
    [(HttpBodyTimeout) (Expired)]
    [_ (TransportFailure)]))

;: Transfer the final response head and body from one fresh exchange, or its
;: redacted failure.
(defenum Round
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

;: Close the transport after an interrupted or rejected write and return the
;: supplied failure category.
(define (fail-send [transport : AuthTransport] [reason : AuthFailure]) : Round
  (close-transport transport)
  (RoundFailed reason))

;: Consume the frame and transport together. A positive write advances
;: exactly its accepted count. Every return or abandoned owner wipes the frame.
(define (send-frame
  [input : AuthFrame]
  [transport : AuthTransport]
  [control-poll
    : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [fuel : (&mut i64)]) : Round
  (let
    [size (secret.bytes-length (& input.bytes))]
    [io-bytes input.io-bytes]
    [prepared input.prepared]
    (with
      ([frame input.bytes secret.close-bytes])
      (unless
        (string.eq input.destination transport.destination)
        (return (fail-send transport (TargetMismatch))))
      (let
        [offset : i64 0]
        [interest : exchange.HttpExchangeInterest
          (exchange.HttpExchangeAdvance)]
        (while (< offset size)
          (when
            (<= (deref fuel) 0)
            (return (fail-send transport (BudgetExhausted))))
          (set! (deref fuel) (- (deref fuel) 1))
          (match (control-poll interest)
            [(HttpExchangeCancel) (return (fail-send transport (Cancelled)))]
            [(HttpExchangeTimeout) (return (fail-send transport (Expired)))]
            [_ unit])
          (let
            [offered (math.i64-min (- size offset) io-bytes)]
            (unless
              (> offered 0)
              (return (fail-send transport (InvalidLimits))))
            (let
              [offer : (SensitiveOffer frame)
                (SensitiveOffer (& frame) offset offered)]
              (match (transport.write
                transport.context
                (& offer)
                offset
                offered)
                [(HttpExchangeProgress n)
                  (unless
                    (exchange.valid-progress? n offered)
                    (return (fail-send transport (TransportFailure))))
                  (+= offset n)
                  (set! interest (exchange.HttpExchangeAdvance))]
                [(HttpExchangeWouldBlock)
                  (set! interest (exchange.HttpExchangeWritable))]
                [(HttpExchangeTerminal signal)
                  (return (fail-send transport (transport-failure signal)))]))))))
    (receive-response
      (unsafe
        (exchange.receive-after-send
          (exchange.begin-prepared transport.connection prepared)
          size))
      control-poll
      fuel)))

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