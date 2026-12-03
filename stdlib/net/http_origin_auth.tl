;# Finite origin authentication for a checked request.
;# Pass the owned final exchange response. A 401 closes the old
;# transport before provider selection. Every retry obtains a fresh bound
;# transport and spends the same operation budget. The driver returns a final
;# response body to its caller, including ownership of the connection.
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.net.http_auth as auth)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_types as http)
(import stdlib.net.url)
(import stdlib.crypto_secret as secret)
(import stdlib.str_cat)
(import stdlib.string)

;: Let a provider decline, report a redacted failure, or transfer ownership of
;: one scoped credential.
(defenum ProviderResult
  (:cleanup drop-provider)
  (Supply wire.OriginCredential (:owned))
  (Decline)
  (ProviderFailed))

;: The callback sees only bounded request metadata, challenges, the original
;: replay decision, and the shared cancellation and operation budget.
(defstruct ProviderRequest
  (:lifetimes r c)
  (origin (& r url.HttpOrigin))
  (method (& r bytes))
  (target (& r bytes))
  (challenges (& c auth.HttpAuthChallenges))
  (attempt i64)
  (max-attempts i64)
  (operations-left i64)
  (replay (& r redirect.HttpRedirectBodyAction))
  (control (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)))

;: Supply the credential provider, fresh transport opener, and cancellation or
;: readiness callback for a logical request.
(defstruct AuthCallbacks
  (provide (-> (& request (ProviderRequest r c)) ProviderResult))
  (open (-> (& r url.HttpOrigin) (& r bytes) wire.OpenResult))
  (control (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)))

;: Bound credential attempts, transport steps, field-value bytes, challenge
;: parsing, and each individual exchange.
(defstruct DriverLimits
  (attempts i64)
  (operations i64)
  (value-bytes i64)
  (parser auth.HttpAuthLimits)
  (exchange exchange.HttpExchangeLimits))

;: Allow three credential attempts and 4096 transport steps, with an 8192-byte
;: credential cap and the default parser and exchange limits.
(define (default-driver-limits) : DriverLimits
  (DriverLimits
    3
    4096
    8192
    (auth.default-auth-limits)
    (exchange.default-exchange-limits)))

;: Report the cumulative attempt count with either an owned final response body
;: or a redacted terminal failure.
(defenum AuthResult
  (:cleanup close-result)
  (AuthenticatedResponse i64 exchange.HttpExchangeBody (:owned))
  (AuthStopped i64 wire.AuthFailure))

;: Compare the initialized bytes of two public challenge components exactly.
(define (same-buffer? [a : (& byte_buf.ByteBuf)] [b : (& byte_buf.ByteBuf)]) : bool
  (wire.same-bytes? (byte_buf.as-bytes a) (byte_buf.as-bytes b)))

;: Compare the parser's normalized names and decoded values. No digest or
;: ambiguous concatenation can make different protection spaces compare equal.
(define (same-challenges?
  [a : (& a auth.HttpAuthChallenges)]
  [b : (& b auth.HttpAuthChallenges)]) : bool
  (when (!= (auth.challenge-count a) (auth.challenge-count b)) (return false))
  (for [i (iterator.range 0 (auth.challenge-count a))]
    (let
      [left : (& a auth.HttpAuthChallenge) (auth.challenge-ref a i)]
      [right : (& b auth.HttpAuthChallenge) (auth.challenge-ref b i)]
      (unless
        (and
          (same-buffer? (& left.scheme) (& right.scheme))
          (same-buffer? (& left.token68) (& right.token68))
          (= (auth.param-count left) (auth.param-count right)))
        (return false))
      (for [j (iterator.range 0 (auth.param-count left))]
        (let
          [lp : (& a auth.HttpAuthParam) (auth.param-ref left j)]
          [rp : (& b auth.HttpAuthParam) (auth.param-ref right j)]
          (unless
            (and
              (same-buffer? (& lp.name) (& rp.name))
              (same-buffer? (& lp.value) (& rp.value)))
            (return false))))))
  true)

;: Retain this session across every redirect of one logical request. Only
;: checked challenge metadata is retained. Credentials are scoped to one send.
(defstruct AuthSession
  (limits DriverLimits (:opaque))
  (seen (__tl_dyn-array auth.HttpAuthChallenges) (:opaque))
  (targets (__tl_dyn-array String) (:opaque))
  (recorded i64 (:opaque))
  (attempt i64 (:opaque))
  (fuel i64 (:opaque)))

;: Return a fresh authentication session or reject its configured limits before
;: allocating challenge history.
(defenum SessionResult
  (SessionReady AuthSession)
  (BadSessionLimits))

;: Validate the limits and allocate bounded challenge history for one logical
;: request, including its redirects.
(define (new-session [limits : DriverLimits]) : SessionResult
  (if (and
    (>= limits.attempts 0)
    (<= limits.attempts 16)
    (> limits.operations 0)
    (> limits.value-bytes 0)
    (<= limits.value-bytes (secret.max-capacity))
    (auth.auth-limits-valid? (& limits.parser))
    (exchange.exchange-limits-valid? (& limits.exchange)))
    (SessionReady
      (AuthSession
        limits
        (__tl_make-array auth.HttpAuthChallenges limits.attempts)
        (__tl_make-array String limits.attempts)
        0
        0
        limits.operations))
    (BadSessionLimits)))

;: Remaining shared request and response-head steps for this logical request.
(define (operations-left [state : (& AuthSession)]) : i64
  state.fuel)

;: Copy the per-exchange bounds validated for this session.
(define (session-exchange-limits [state : (&mut state AuthSession)]) : exchange.HttpExchangeLimits
  (clone.deep state.limits.exchange))

;: Credential attempts already made across all targets of this request.
(define (attempt-count [state : (& AuthSession)]) : i64
  state.attempt)

;: Charge one upload/head step against the authentication session's budget.
(define (charge-operation! [state : (&mut AuthSession)]) : unit
  (when (> state.fuel 0) (set! state.fuel (- state.fuel 1))))

;: Drive public request bytes and the response head using the same operation
;: budget as sensitive sends and their responses.
(define (drive-public
  [state : (&mut AuthSession)]
  [pending : exchange.HttpExchangePending]
  [callbacks : (& AuthCallbacks)]) : wire.Round
  (wire.receive-response
    (exchange.HttpExchangeHeadPending (exchange.HttpExchangeAdvance) pending)
    callbacks.control
    (&mut state.fuel)))

;: Invoke the provider with borrowed metadata for the exact challenged target.
(define (provider-call
  [origin : (& r url.HttpOrigin)]
  [method : (& r bytes)]
  [target : (& r bytes)]
  [action : (& r redirect.HttpRedirectBodyAction)]
  [list : (& c auth.HttpAuthChallenges)]
  [attempt : i64]
  [limits : DriverLimits]
  [fuel : i64]
  [callbacks : (& AuthCallbacks)]) : ProviderResult
  (let
    [request : (ProviderRequest r c)
      (ProviderRequest
        origin
        method
        target
        list
        attempt
        limits.attempts
        fuel
        action
        callbacks.control)]
    (callbacks.provide (& request))))

;: Ask the opener for a fresh transport for the canonical origin and target.
(define (open-for-target
  [origin : (& r url.HttpOrigin)]
  [target : (& r bytes)]
  [callbacks : (& AuthCallbacks)]) : wire.OpenResult
  (callbacks.open origin target))

;: Decide whether a checked response can be returned or needs one retry.
(defenum AuthDecision
  (:cleanup drop-auth-decision)
  (AuthReturn exchange.HttpExchangeBody (:owned))
  (AuthRetry wire.AuthFrame (:owned))
  (AuthReject wire.AuthFailure))

;: A proxy challenge is unsupported by the direct-origin driver.
(define (proxy-response? [head : (& http.HttpResponseHead)]) : bool
  (let
    [name : String "proxy-authenticate"]
    (or
      (= head.status.code 407)
      (>=
        (http.headers-find (& head.headers) (byte_buf.str-as-bytes (& name)))
        0))))

;: Require the action and body capability to permit the same retry.
(define (retry-action-matches?
  [action : (& redirect.HttpRedirectBodyAction)]
  [capability : (& (source.HttpBodyCapability input))]) : bool
  (match capability
    [(HttpBodyNoBody)
      (match action
        [(or (HttpRedirectBodyNone) (HttpRedirectBodyDrop)) true]
        [_ false])]
    [(HttpBodyTrivialZero)
      (match action
        [(HttpRedirectBodyEmptyFixed) true]
        [_ false])]
    [(HttpBodyReplay replay)
      (match action
        [(HttpRedirectBodyReplay token)
          (source.body-replay-token-eq? token (source.body-replay-token replay))]
        [_ false])]
    [_ false]))

;: Consume the challenge response before any callback. A retry frame can only
;: be created from a matching request identity, checked framing and replay evidence.
(define (authorize
  [state : (&mut state AuthSession)]
  [request : (& r redirect.HttpRedirectRequest)]
  [action : (& r redirect.HttpRedirectBodyAction)]
  [capability : (& (source.HttpBodyCapability input))]
  [approved? : bool]
  [mode : exchange.HttpExchangeRequestMode]
  [body : exchange.HttpExchangeBody]
  [callbacks : (& AuthCallbacks)]) : AuthDecision
  (let
    [limits : DriverLimits (clone.deep state.limits)]
    [head (exchange.exchange-response-head (& body))]
    (when
      (proxy-response? head)
      (exchange.exchange-abandon-body body)
      (return (AuthReject (wire.ProxyUnsupported))))
    (when (!= head.status.code 401) (return (AuthReturn body)))
    (unless
      (exchange.response-matches? (& body) request)
      (exchange.exchange-abandon-body body)
      (return (AuthReject (wire.TargetMismatch))))
    (let
      [index state.recorded]
      [decision
        (with
          ([response body exchange.exchange-abandon-body])
          (when
            (>= state.attempt limits.attempts)
            (return (AuthReject (wire.AttemptsExhausted))))
          (let
            [prepared
              (wire.approved-head
                request
                (exchange.response-request-plan (& response))
                capability
                limits.exchange
                (exchange.response-trailer-policy (& response))
                mode)]
            [parsed
              (auth.parse-challenges
                (exchange.exchange-response-head (& response))
                limits.parser)]
            (tuple prepared parsed)))]
      (+= state.attempt 1)
      (match (callbacks.control (exchange.HttpExchangeAdvance))
        [(HttpExchangeCancel) (return (AuthReject (wire.Cancelled)))]
        [(HttpExchangeTimeout) (return (AuthReject (wire.Expired)))]
        [_ unit])
      (when (<= state.fuel 0) (return (AuthReject (wire.BudgetExhausted))))
      (match (tuple-ref decision 0)
        [(HeaderLimit) (AuthReject (wire.ValueTooLarge))]
        [(UnapprovedTarget) (AuthReject (wire.TargetMismatch))]
        [(ReplayRequired) (AuthReject (wire.BodyReplayRequired))]
        [(Approved prepared)
          (unless
            (and approved? (retry-action-matches? action capability))
            (return (AuthReject (wire.TargetMismatch))))
          (match (tuple-ref decision 1)
            [(ErrHttpAuthParse _) (AuthReject (wire.MalformedChallenges))]
            [(OkHttpAuthParse list)
              (when
                (= (auth.challenge-count (& list)) 0)
                (return (AuthReject (wire.MalformedChallenges))))
              (let
                [target-key
                  (redirect.redirect-identity
                    (& request.method)
                    (& request.url))]
                (for [i (iterator.range 0 index)]
                  (when
                    (and
                      (string.eq target-key (array-ref state.targets i))
                      (same-challenges? (& (array-ref state.seen i)) (& list)))
                    (return (AuthReject (wire.RepeatedChallenges)))))
                (set! (array-ref state.targets index) target-key))
              (set! (array-ref state.seen index) list)
              (set! state.recorded (+ index 1))
              (let
                [challenges (& (array-ref state.seen index))]
                [origin (url.http-url-origin (& request.url))]
                [target (url.http-url-request-target (& request.url))]
                (match (provider-call
                  (& origin)
                  (http.method-bytes (& request.method))
                  (byte_buf.str-as-bytes (& target))
                  action
                  challenges
                  state.attempt
                  limits
                  state.fuel
                  callbacks)
                  [(Decline) (AuthReject (wire.Declined))]
                  [(ProviderFailed) (AuthReject (wire.ProviderFailure))]
                  [(Supply value)
                    (match (wire.build-frame
                      value
                      challenges
                      prepared
                      limits.value-bytes)
                      [(CredentialScope) (AuthReject (wire.ScopeMismatch))]
                      [(InvalidCredential) (AuthReject (wire.InvalidValue))]
                      [(CredentialLimit) (AuthReject (wire.ValueTooLarge))]
                      [(FrameReady frame) (AuthRetry frame)])]))])]))))

;: Send one checked source attempt using the session's shared fuel.
(define (send-public-source
  [state : (&mut AuthSession)]
  [opened : wire.OpenResult]
  [prepared : exchange.HttpPreparedExchange]
  [attempt : (source.HttpBodySource input)]
  [callbacks : (& AuthCallbacks)]) : wire.SourceRound
  (wire.send-public-source
    opened
    prepared
    attempt
    callbacks.control
    (&mut state.fuel)))

;: Send one checked source attempt with the authorization frame.
(define (send-source-approved
  [state : (&mut AuthSession)]
  [opened : wire.OpenResult]
  [frame : wire.AuthFrame]
  [attempt : (source.HttpBodySource input)]
  [callbacks : (& AuthCallbacks)]) : wire.SourceRound
  (wire.send-source-frame
    frame
    opened
    attempt
    callbacks.control
    (&mut state.fuel)))

;: Send one approved bodyless retry with the session's shared fuel.
(define (send-approved
  [state : (&mut AuthSession)]
  [request : (& r redirect.HttpRedirectRequest)]
  [frame : wire.AuthFrame]
  [callbacks : (& AuthCallbacks)]) : wire.Round
  (match (callbacks.control (exchange.HttpExchangeAdvance))
    [(HttpExchangeCancel)
      (wire.wipe-frame frame)
      (wire.RoundFailed (wire.Cancelled))]
    [(HttpExchangeTimeout)
      (wire.wipe-frame frame)
      (wire.RoundFailed (wire.Expired))]
    [_
      (let
        [origin (url.http-url-origin (& request.url))]
        [target (url.http-url-request-target (& request.url))]
        (match (open-for-target
          (& origin)
          (byte_buf.str-as-bytes (& target))
          callbacks)
          [(OpenFailed)
            (wire.wipe-frame frame)
            (wire.RoundFailed (wire.TransportFailure))]
          [(Opened transport)
            (wire.send-frame
              frame
              transport
              callbacks.control
              (&mut state.fuel))]))]))

;: Consume an unread 401/407 response and drive approved bodyless retries.
(define (authenticate
  [state : (&mut AuthSession)]
  [plan : (& plan redirect.HttpRedirectExchange)]
  [body : exchange.HttpExchangeBody]
  [callbacks : (& AuthCallbacks)]) : AuthResult
  (let
    [capability (redirect.manual-body-capability (& plan.request.body-plan))]
    (match (authorize
      state
      (& plan.request)
      (& plan.body-action)
      (& capability)
      (wire.approved-redirect? plan)
      (match (& plan.request.body-plan)
        [(HttpRequestPlanFixed 0) (exchange.ExchangeEmptyFixed)]
        [_ (exchange.ExchangeBodyless)])
      body
      callbacks)
      [(AuthReturn stream) (AuthenticatedResponse state.attempt stream)]
      [(AuthReject reason) (AuthStopped state.attempt reason)]
      [(AuthRetry frame)
        (match (send-approved state (& plan.request) frame callbacks)
          [(RoundFailed reason) (AuthStopped state.attempt reason)]
          [(RoundResponse stream) (authenticate state plan stream callbacks)])])))

;: A version-one machine-event payload. Every text field is module-owned.
;: No API accepts a peer string, URL, credential, or provider message here.
(define (failure-event [attempt : i64] [failure : wire.AuthFailure]) : String
  (let
    [reason : String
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
        [(TransportFailure) "transport-failure"])]
    (str_cat.str-cat
      "{\"schema_version\":1,\"kind\":\"http-auth-failure\",\"phase\":\"origin-auth\",\"attempt\":"
      (string.int->string attempt)
      ",\"reason\":\""
      reason
      "\"}")))