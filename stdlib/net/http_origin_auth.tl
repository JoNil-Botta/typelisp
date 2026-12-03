;# Finite origin authentication for a redirect-approved bodyless request.
;# Pass the owned final exchange response. A 401 closes the old
;# transport before provider selection. Every retry obtains a fresh bound
;# transport and spends the same operation budget. The driver returns a final
;# response body to its caller, including ownership of the connection.
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.net.http_auth as auth)
(import stdlib.net.http_auth_wire as wire)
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

;: Invoke the provider with the approved request metadata, ordered challenges
;: and remaining budget.
(define (provider-call
  [plan : (& r redirect.HttpRedirectExchange)]
  [list : (& c auth.HttpAuthChallenges)]
  [attempt : i64]
  [limits : DriverLimits]
  [fuel : i64]
  [callbacks : (& AuthCallbacks)]) : ProviderResult
  (let
    [request : (ProviderRequest r c)
      (ProviderRequest
        (& plan.origin)
        (http.method-bytes (& plan.request.method))
        (http.request-target-bytes (& plan.target))
        list
        attempt
        limits.attempts
        fuel
        (& plan.body-action)
        callbacks.control)]
    (callbacks.provide (& request))))

;: Ask the opener for a fresh transport for the canonical origin and target.
(define (open-for-target
  [origin : (& r url.HttpOrigin)]
  [target : (& r bytes)]
  [callbacks : (& AuthCallbacks)]) : wire.OpenResult
  (callbacks.open origin target))

;: Open a fresh transport for an approved authentication retry.
(define (open-for-plan
  [plan : (& r redirect.HttpRedirectExchange)]
  [callbacks : (& AuthCallbacks)]) : wire.OpenResult
  (open-for-target
    (& plan.origin)
    (http.request-target-bytes (& plan.target))
    callbacks))

;: Request one credential, validate and frame it, then check cancellation
;: before opening and driving a fresh exchange.
(define (retry-once
  [plan : (& r redirect.HttpRedirectExchange)]
  [request : wire.ApprovedHead]
  [list : (& c auth.HttpAuthChallenges)]
  [attempt : i64]
  [fuel : (&mut i64)]
  [limits : DriverLimits]
  [callbacks : (& AuthCallbacks)]) : wire.Round
  (match (provider-call plan list attempt limits (deref fuel) callbacks)
    [(Decline) (RoundFailed (wire.Declined))]
    [(ProviderFailed) (RoundFailed (wire.ProviderFailure))]
    [(Supply value)
      (match (wire.build-frame value list request limits.value-bytes)
        [(CredentialScope) (RoundFailed (wire.ScopeMismatch))]
        [(InvalidCredential) (RoundFailed (wire.InvalidValue))]
        [(CredentialLimit) (RoundFailed (wire.ValueTooLarge))]
        [(FrameReady frame)
          (match (callbacks.control (exchange.HttpExchangeAdvance))
            [(HttpExchangeCancel)
              (wire.wipe-frame frame)
              (RoundFailed (wire.Cancelled))]
            [(HttpExchangeTimeout)
              (wire.wipe-frame frame)
              (RoundFailed (wire.Expired))]
            [_
              (match (open-for-plan plan callbacks)
                [(OpenFailed)
                  (wire.wipe-frame frame)
                  (RoundFailed (wire.TransportFailure))]
                [(Opened transport)
                  (wire.send-frame frame transport callbacks.control fuel)])])])]))

;: Consume an unread 401/407 response before opening a fresh connection.
;: Recursion only crosses a credential attempt (hard ceiling of sixteen).
(define (authenticate
  [state : (&mut state AuthSession)]
  [plan : (& plan redirect.HttpRedirectExchange)]
  [body : exchange.HttpExchangeBody]
  [callbacks : (& AuthCallbacks)]) : AuthResult
  (let
    [limits : DriverLimits (clone.deep state.limits)]
    [status
      (let
        [head (exchange.exchange-response-head (& body))]
        head.status.code)]
    (when
      (= status 407)
      (exchange.exchange-abandon-body body)
      (return (AuthStopped state.attempt (wire.ProxyUnsupported))))
    (when (!= status 401) (return (AuthenticatedResponse state.attempt body)))
    (unless
      (exchange.response-matches? (& body) plan)
      (exchange.exchange-abandon-body body)
      (return (AuthStopped state.attempt (wire.TargetMismatch))))
    (let
      [index state.recorded]
      [trailers (exchange.response-trailer-policy (& body))]
      [sent-framing (exchange.response-request-framing (& body))]
      [parsed
        (with
          ([response body exchange.exchange-abandon-body])
          (when
            (>= state.attempt limits.attempts)
            (return (AuthStopped state.attempt (wire.AttemptsExhausted))))
          (auth.parse-challenges
            (exchange.exchange-response-head (& response))
            limits.parser))]
      (set! state.attempt (+ state.attempt 1))
      (match (callbacks.control (exchange.HttpExchangeAdvance))
        [(HttpExchangeCancel)
          (return (AuthStopped state.attempt (wire.Cancelled)))]
        [(HttpExchangeTimeout)
          (return (AuthStopped state.attempt (wire.Expired)))]
        [_ unit])
      (when
        (<= state.fuel 0)
        (return (AuthStopped state.attempt (wire.BudgetExhausted))))
      (match (wire.approved-head plan sent-framing limits.exchange trailers)
        [(HeaderLimit) (AuthStopped state.attempt (wire.ValueTooLarge))]
        [(UnapprovedTarget) (AuthStopped state.attempt (wire.TargetMismatch))]
        [(ReplayRequired) (AuthStopped state.attempt (wire.BodyReplayRequired))]
        [(Approved request)
          (match parsed
            [(ErrHttpAuthParse _)
              (AuthStopped state.attempt (wire.MalformedChallenges))]
            [(OkHttpAuthParse list)
              (when
                (= (auth.challenge-count (& list)) 0)
                (return (AuthStopped state.attempt (wire.MalformedChallenges))))
              (let
                [target-key
                  (redirect.redirect-identity
                    (& plan.request.method)
                    (& plan.request.url))]
                (for [i (iterator.range 0 index)]
                  (when
                    (and
                      (string.eq target-key (array-ref state.targets i))
                      (same-challenges? (& (array-ref state.seen i)) (& list)))
                    (return
                      (AuthStopped state.attempt (wire.RepeatedChallenges)))))
                (set! (array-ref state.targets index) target-key))
              (set! (array-ref state.seen index) list)
              (set! state.recorded (+ index 1))
              (match (retry-once
                plan
                request
                (& (array-ref state.seen index))
                state.attempt
                (&mut state.fuel)
                limits
                callbacks)
                [(RoundFailed reason) (AuthStopped state.attempt reason)]
                [(RoundResponse stream)
                  (authenticate state plan stream callbacks)])])]))))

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