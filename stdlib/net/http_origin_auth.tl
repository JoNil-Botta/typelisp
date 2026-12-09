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
(import stdlib.net.url)
(import stdlib.crypto_secret as secret)
(import stdlib.str_cat)
(import stdlib.string)

;: Let a provider decline, report a redacted failure, or transfer ownership of
;: one scoped credential.
(defenum ProviderResult
  (:must-use)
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

;: The application's credential callback, as a client configures it.
(defstruct CredentialProvider
  (provide (-> (& request (ProviderRequest r c)) ProviderResult)))

;: The credential provider and cancellation or readiness callback that
;: authorize one challenged response.
(defstruct AuthProvider
  (credentials CredentialProvider)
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
  (:must-use)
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

;: Whether the limits are finite and each component is valid.
(define (driver-limits-valid? [limits : (& DriverLimits)]) : bool
  (and
    (>= limits.attempts 0)
    (<= limits.attempts 16)
    (> limits.operations 0)
    (> limits.value-bytes 0)
    (<= limits.value-bytes (secret.max-capacity))
    (auth.auth-limits-valid? (& limits.parser))
    (exchange.exchange-limits-valid? (& limits.exchange))))

;: Return a fresh authentication session or reject its configured limits before
;: allocating challenge history.
(defenum SessionResult
  (:must-use)
  (SessionReady AuthSession)
  (BadSessionLimits))

;: Validate the limits and allocate bounded challenge history for one logical
;: request, including its redirects.
(define (new-session [limits : DriverLimits]) : SessionResult
  (if (driver-limits-valid? (& limits))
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

;: Call the application's credential callback.
(define (ask
  [credentials : (& CredentialProvider)]
  [request : (& request (ProviderRequest r c))]) : ProviderResult
  (credentials.provide request))

;: Invoke the provider using only metadata from the approved challenged attempt.
(define (provider-call
  [head : (& h wire.ApprovedHead)]
  [state : (& AuthSession)]
  [provider : (& AuthProvider)]) : ProviderResult
  (let
    [metadata (wire.approved-metadata head)]
    [request : (ProviderRequest h h)
      (ProviderRequest
        (& metadata.origin)
        (byte_buf.as-bytes (& metadata.method))
        (byte_buf.as-bytes (& metadata.target))
        (& metadata.challenges)
        state.attempt
        state.limits.attempts
        state.fuel
        (& metadata.action)
        provider.control)]
    (ask (& provider.credentials) (& request))))

;: Ask the opener for a fresh transport for the canonical origin and target.
(define (open-for-target
  [origin : (& r url.HttpOrigin)]
  [target : (& r bytes)]
  [callbacks : (& AuthCallbacks)]) : wire.OpenResult
  (callbacks.open origin target))

;: Decide whether a checked response can be returned or needs one retry.
(defenum AuthDecision
  (:must-use)
  (:cleanup drop-auth-decision)
  (AuthReturn exchange.HttpExchangeBody (:owned))
  (AuthRetry wire.AuthFrame (:owned))
  (AuthReject wire.AuthFailure))

;: Choose the checked request for a direct challenge or a planner-approved redirect.
(defenum AuthTarget
  (:lifetimes r)
  (AuthDirect
    (& r redirect.HttpRedirectRequest)
    (& r redirect.HttpRedirectBodyAction))
  (AuthRedirect (& r redirect.HttpRedirectExchange)))

;: Consume the challenge response before any callback. A retry frame can only
;: be created from a matching request identity, checked framing and replay evidence.
(define (authorize-target
  [state : (&mut state AuthSession)]
  [target : (AuthTarget r)]
  [mode : exchange.HttpExchangeRequestMode]
  [body : exchange.HttpExchangeBody]
  [provider : (& AuthProvider)]) : AuthDecision
  (let
    [limits : DriverLimits (clone.deep state.limits)]
    [request : (& r redirect.HttpRedirectRequest)
      (match target
        [(AuthDirect request _) request]
        [(AuthRedirect plan) (& plan.request)])]
    [action : (& r redirect.HttpRedirectBodyAction)
      (match target
        [(AuthDirect _ action) action]
        [(AuthRedirect plan) (& plan.body-action)])]
    [head (exchange.exchange-response-head (& body))]
    (when
      (wire.proxy-response? head)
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
          (wire.approved-head
            request
            (& response)
            action
            limits.parser
            limits.exchange
            mode))]
      (+= state.attempt 1)
      (match (provider.control (exchange.HttpExchangeAdvance))
        [(HttpExchangeCancel) (return (AuthReject (wire.Cancelled)))]
        [(HttpExchangeTimeout) (return (AuthReject (wire.Expired)))]
        [_ unit])
      (when (<= state.fuel 0) (return (AuthReject (wire.BudgetExhausted))))
      (match decision
        [(BadChallenges) (AuthReject (wire.MalformedChallenges))]
        [(HeaderLimit) (AuthReject (wire.ValueTooLarge))]
        [(UnapprovedTarget) (AuthReject (wire.TargetMismatch))]
        [(ReplayRequired) (AuthReject (wire.BodyReplayRequired))]
        [(Approved prepared)
          (unless
            (match target
              [(AuthRedirect plan) (wire.approved-redirect? plan)]
              [_ true])
            (return (AuthReject (wire.TargetMismatch))))
          (let
            [metadata (wire.approved-metadata (& prepared))]
            [challenges (& metadata.challenges)]
            [target-key
              (redirect.redirect-identity (& request.method) (& request.url))]
            (for [i (iterator.range 0 index)]
              (when
                (and
                  (string.eq target-key (array-ref state.targets i))
                  (same-challenges? (& (array-ref state.seen i)) challenges))
                (return (AuthReject (wire.RepeatedChallenges)))))
            (set! (array-ref state.targets index) target-key)
            (let
              [result
                (match (provider-call (& prepared) state provider)
                  [(Decline) (AuthReject (wire.Declined))]
                  [(ProviderFailed) (AuthReject (wire.ProviderFailure))]
                  [(Supply value)
                    (match (wire.build-frame
                      value
                      (&mut prepared)
                      limits.value-bytes)
                      [(CredentialScope) (AuthReject (wire.ScopeMismatch))]
                      [(InvalidCredential) (AuthReject (wire.InvalidValue))]
                      [(CredentialLimit) (AuthReject (wire.ValueTooLarge))]
                      [(FrameReady frame) (AuthRetry frame)])])]
              (set! (array-ref state.seen index) (wire.into-history prepared))
              (set! state.recorded (+ index 1))
              result))]))))

;: Authorize a challenged request driven directly by the caller.
(define (authorize
  [state : (&mut AuthSession)]
  [request : (& r redirect.HttpRedirectRequest)]
  [action : (& r redirect.HttpRedirectBodyAction)]
  [mode : exchange.HttpExchangeRequestMode]
  [body : exchange.HttpExchangeBody]
  [callbacks : (& AuthCallbacks)]) : AuthDecision
  (authorize-with
    state
    request
    action
    mode
    body
    (& (AuthProvider (CredentialProvider callbacks.provide) callbacks.control))))

;: Authorize a challenged request whose caller opens its own transports.
(define (authorize-with
  [state : (&mut AuthSession)]
  [request : (& r redirect.HttpRedirectRequest)]
  [action : (& r redirect.HttpRedirectBodyAction)]
  [mode : exchange.HttpExchangeRequestMode]
  [body : exchange.HttpExchangeBody]
  [provider : (& AuthProvider)]) : AuthDecision
  (authorize-target state (AuthDirect request action) mode body provider))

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

;: Send one approved bodyless retry on a transport the caller opened and
;: attested, under this session's shared step budget.
(define (send-on-transport
  [state : (&mut AuthSession)]
  [frame : wire.AuthFrame]
  [transport : wire.AuthTransport]
  [control : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]) : wire.Round
  (wire.send-frame frame transport control (&mut state.fuel)))

;: Send one approved retry with a fresh body source on a transport the
;: caller opened and attested, under this session's shared step budget.
(define (send-source-on-transport
  [state : (&mut AuthSession)]
  [frame : wire.AuthFrame]
  [transport : wire.AuthTransport]
  [attempt : (source.HttpBodySource input)]
  [control : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]) : wire.SourceRound
  (wire.send-source-frame
    frame
    (wire.Opened transport)
    attempt
    control
    (&mut state.fuel)))

;: Consume an unread 401/407 response and drive approved bodyless retries.
(define (authenticate
  [state : (&mut AuthSession)]
  [plan : (& plan redirect.HttpRedirectExchange)]
  [body : exchange.HttpExchangeBody]
  [callbacks : (& AuthCallbacks)]) : AuthResult
  (match (authorize-target
    state
    (AuthRedirect plan)
    (match (& plan.request.body-plan)
      [(HttpRequestPlanFixed 0) (exchange.ExchangeEmptyFixed)]
      [_ (exchange.ExchangeBodyless)])
    body
    (& (AuthProvider (CredentialProvider callbacks.provide) callbacks.control)))
    [(AuthReturn stream) (AuthenticatedResponse state.attempt stream)]
    [(AuthReject reason) (AuthStopped state.attempt reason)]
    [(AuthRetry frame)
      (match (send-approved state (& plan.request) frame callbacks)
        [(RoundFailed reason) (AuthStopped state.attempt reason)]
        [(RoundResponse stream) (authenticate state plan stream callbacks)])]))

;: A version-one machine-event payload. Every text field is module-owned.
;: No API accepts a peer string, URL, credential, or provider message here.
(define (failure-event [attempt : i64] [failure : wire.AuthFailure]) : String
  (str_cat.str-cat
    "{\"schema_version\":1,\"kind\":\"http-auth-failure\",\"phase\":\"origin-auth\",\"attempt\":"
    (string.int->string attempt)
    ",\"reason\":\""
    (wire.failure-reason failure)
    "\"}"))