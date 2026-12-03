;# Drive an HTTP request over injected transports, following approved redirects.
;#
;# Start with a checked request and its field provenance. A nonempty or chunked
;# initial upload yields a pending owner driven by existing exchange inputs.
;# Bodyless requests and redirected exchanges run to their final head. Origin
;# authentication is available on planner-approved follow-ups. The initial 401
;# is delivered to the caller. A terminal response carries its unread body.
(import stdlib.byte_buf)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_origin_auth as auth)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)
(import stdlib.net.url)

;: Absolute time on the caller's monotonic clock in milliseconds. The clock
;: reports a negative value if unavailable. Callbacks that wait or open must
;: complete by this same deadline.
(defstruct ChainDeadline
  (expires-ms i64)
  (now-ms (-> i64)))

;: Treat an unavailable clock like an elapsed deadline.
(define (deadline-expired? [deadline-ms : i64] [now-ms : i64]) : bool
  (or (< now-ms 0) (>= now-ms deadline-ms)))

;: Apply the same deadline before and after each readiness or cancellation poll.
(define (deadline-control
  [deadline-ms : i64]
  [now-ms : (-> i64)]
  [poll : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]) : (->
    exchange.HttpExchangeInterest
    exchange.HttpExchangeControl)
  (lambda ([interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
    (if (deadline-expired? deadline-ms (now-ms))
      (exchange.HttpExchangeTimeout)
      (let
        [result (poll interest)]
        (if (deadline-expired? deadline-ms (now-ms))
          (exchange.HttpExchangeTimeout)
          result)))))

;: Counts and redirect history of the logical request. Authentication attempts
;: never add entries to redirect history.
(defstruct ChainProgress
  (history redirect.HttpRedirectHistory)
  (auth-attempts i64))

;: A rejected follow-up retains the planner's error, including replay required.
(defenum ChainFailure
  (ChainPreparationFailed exchange.HttpExchangeRejection)
  (ChainRedirectRejected redirect.HttpRedirectError)
  (ChainDriverStopped wire.AuthFailure)
  (ChainUploadFailed exchange.HttpExchangeError))

;: Settings and cumulative authentication state shared by every exchange.
(defstruct ChainState
  (policy redirect.HttpRedirectPolicy (:opaque))
  (trailers policy.HttpTrailerPolicy (:opaque))
  (session auth.AuthSession (:opaque))
  (deadline ChainDeadline (:opaque))
  (callbacks auth.AuthCallbacks (:opaque)))

;: Exclusive initial upload owner. Closing it abandons the current transport.
(defstruct ChainUpload
  (:cleanup abandon-upload)
  (pending exchange.HttpExchangePending (:opaque) (:owned))
  (interest exchange.HttpExchangeInterest (:opaque))
  (state ChainState (:opaque))
  (request redirect.HttpRedirectRequest (:opaque)))

;: Return an upload to drive, an unread final response, or a terminal failure.
(defenum ChainStep
  (:cleanup drop-chain-step)
  (ChainUploading ChainUpload (:owned))
  (ChainResponse ChainProgress exchange.HttpExchangeBody (:owned))
  (ChainStopped ChainProgress ChainFailure))

;: Inspect upload progress before advancing the caller's payload slice.
(define (upload-counts [upload : (& ChainUpload)]) : exchange.HttpExchangeCounts
  (exchange.exchange-head-counts (& upload.pending)))

;: Check whether the encoder has accepted the caller's explicit finish.
(define (upload-finish-accepted? [upload : (& ChainUpload)]) : bool
  (exchange.exchange-upload-finish-accepted? (& upload.pending)))

;: Revalidate the public request under the exchange limits before opening.
(define (prepare
  [state : (&mut state ChainState)]
  [request : (& r redirect.HttpRedirectRequest)]
  [mode : exchange.HttpExchangeRequestMode]) : exchange.HttpExchangePreparation
  (exchange.prepare-url-request
    (http.HttpMethod
      (byte_buf.from-bytes (http.method-bytes (& request.method))))
    (& request.url)
    (http.clone-http-headers (redirect.redirect-request-headers request))
    (auth.session-exchange-limits (&mut state.session))
    (policy.clone-http-trailer-policy (& state.trailers))
    mode))

;: Infer the first exchange's mode from its checked body shape. Callers drive
;: real uploads with the exchange's existing push and finish inputs.
(define (initial-mode
  [request : (& redirect.HttpRedirectRequest)]
  [upload-limits : encode.HttpRequestBodyLimits]) : exchange.HttpExchangeRequestMode
  (match (& request.body-plan)
    [(HttpRequestPlanNone) (exchange.ExchangeBodyless)]
    [(HttpRequestPlanFixed 0) (exchange.ExchangeEmptyFixed)]
    [(HttpRequestPlanFixed size)
      (exchange.ExchangeUpload (http.HttpRequestBodyFixed size) upload-limits)]
    [(HttpRequestPlanChunked permission _)
      (exchange.ExchangeUpload
        (http.HttpRequestBodyChunked permission)
        upload-limits)]))

;: Advance only while the same chain deadline and operation budget allow it.
(defenum ChainGate
  (Proceed)
  (Stop wire.AuthFailure))

;: Check fuel before polling readiness for the next operation.
(define (gate
  [state : (& state ChainState)]
  [interest : exchange.HttpExchangeInterest]) : ChainGate
  (when
    (<= (auth.operations-left (& state.session)) 0)
    (return (Stop (wire.BudgetExhausted))))
  (match (state.callbacks.control interest)
    [(HttpExchangeCancel) (Stop (wire.Cancelled))]
    [(HttpExchangeTimeout) (Stop (wire.Expired))]
    [_ (Proceed)]))

;: Recheck control and available fuel immediately before a fresh open.
(define (open-public
  [state : (& state ChainState)]
  [destination : (& url.HttpUrl)]
  [prepared : exchange.HttpPreparedExchange]) : wire.PublicStart
  (match (gate state (exchange.HttpExchangeAdvance))
    [(Stop reason) (return (wire.PublicFailed reason))]
    [(Proceed) unit])
  (let
    [address
      (tuple
        (url.http-url-origin destination)
        (url.http-url-request-target destination))]
    (wire.begin-public
      (auth.open-for-target
        (& (tuple-ref address 0))
        (byte_buf.str-as-bytes (& (tuple-ref address 1)))
        (& state.callbacks))
      prepared)))

;: Report redirect history with the current authentication attempt count.
(define (progress
  [state : (& state ChainState)]
  [history : redirect.HttpRedirectHistory]) : ChainProgress
  (ChainProgress history (auth.attempt-count (& state.session))))

;: Follow at most the redirect planner's hard limit of 64 hops. Abandon the
;: intermediate body before any follow-up open, and run origin auth against
;: the exact plan that produced the response.
(define (follow
  [state : (&mut ChainState)]
  [request : (& redirect.HttpRedirectRequest)]
  [history : redirect.HttpRedirectHistory]
  [response : exchange.HttpExchangeBody]) : ChainStep
  (when
    (deadline-expired? state.deadline.expires-ms (state.deadline.now-ms))
    (exchange.exchange-abandon-body response)
    (return
      (ChainStopped
        (progress state history)
        (ChainDriverStopped (wire.Expired)))))
  (when
    (= (exchange.exchange-response-head (& response)).status.code 407)
    (exchange.exchange-abandon-body response)
    (return
      (ChainStopped
        (progress state history)
        (ChainDriverStopped (wire.ProxyUnsupported)))))
  (match (redirect.plan-redirect
    request
    (exchange.exchange-response-head (& response))
    (& state.policy)
    (& history))
    [(HttpDoNotRedirect _) (ChainResponse (progress state history) response)]
    [(HttpRedirectRejected reason)
      (exchange.exchange-abandon-body response)
      (ChainStopped (progress state history) (ChainRedirectRejected reason))]
    [(HttpRedirectFreshExchange next)
      (exchange.exchange-abandon-body response)
      (let
        [mode
          (match next.body-action
            [(HttpRedirectBodyEmptyFixed) (exchange.ExchangeEmptyFixed)]
            [_ (exchange.ExchangeBodyless)])]
        [prepared
          (match (prepare state (& next.request) mode)
            [(HttpPrepared prepared) prepared]
            [(HttpPreparationRejected reason)
              (return
                (ChainStopped
                  (progress state history)
                  (ChainPreparationFailed reason)))])]
        (match (open-public state (& next.request.url) prepared)
          [(PublicFailed reason)
            (ChainStopped (progress state history) (ChainDriverStopped reason))]
          [(PublicPending pending)
            (match (auth.drive-public
              (&mut state.session)
              pending
              (& state.callbacks))
              [(RoundFailed reason)
                (ChainStopped
                  (progress state next.history)
                  (ChainDriverStopped reason))]
              [(RoundResponse body)
                (match (auth.authenticate
                  (&mut state.session)
                  (& next)
                  body
                  (& state.callbacks))
                  [(AuthStopped _ reason)
                    (ChainStopped
                      (progress state next.history)
                      (ChainDriverStopped reason))]
                  [(AuthenticatedResponse _ body)
                    (follow state (& next.request) next.history body)])])]))]))

;: Start redirect decisions from the first request with empty history.
(define (follow-initial
  [state : ChainState]
  [request : (& redirect.HttpRedirectRequest)]
  [response : exchange.HttpExchangeBody]) : ChainStep
  (follow (&mut state) request (redirect.redirect-history-empty) response))

;: Start the logical request under one absolute deadline and operation budget.
;: The returned pending owner is used only for the initial upload.
(define (start
  [request : redirect.HttpRedirectRequest]
  [redirect-policy : redirect.HttpRedirectPolicy]
  [limits : auth.DriverLimits]
  [upload-limits : encode.HttpRequestBodyLimits]
  [trailers : policy.HttpTrailerPolicy]
  [deadline : ChainDeadline]
  [callbacks : auth.AuthCallbacks]) : ChainStep
  (set!
    callbacks.control
    (deadline-control deadline.expires-ms deadline.now-ms callbacks.control))
  (let
    [session
      (match (auth.new-session limits)
        [(SessionReady session) session]
        [(BadSessionLimits)
          (return
            (ChainStopped
              (ChainProgress (redirect.redirect-history-empty) 0)
              (ChainDriverStopped (wire.InvalidLimits))))])]
    [state (ChainState redirect-policy trailers session deadline callbacks)]
    [progress (ChainProgress (redirect.redirect-history-empty) 0)]
    [mode (initial-mode (& request) upload-limits)]
    [upload?
      (match (& mode)
        [(ExchangeUpload _ _) true]
        [_ false])]
    [prepared
      (match (prepare (&mut state) (& request) mode)
        [(HttpPrepared prepared) prepared]
        [(HttpPreparationRejected reason)
          (return (ChainStopped progress (ChainPreparationFailed reason)))])]
    (match (open-public (& state) (& request.url) prepared)
      [(PublicFailed reason)
        (ChainStopped progress (ChainDriverStopped reason))]
      [(PublicPending pending)
        (if upload?
          (ChainUploading
            (ChainUpload pending (exchange.HttpExchangeAdvance) state request))
          (match (auth.drive-public
            (&mut state.session)
            pending
            (& state.callbacks))
            [(RoundFailed reason)
              (ChainStopped progress (ChainDriverStopped reason))]
            [(RoundResponse body) (follow-initial state (& request) body)]))])))

;: Present one upload input or poll. Once the final head arrives, the chain
;: automatically drives any approved bodyless follow-ups.
(define (upload-step
  [upload : ChainUpload]
  [input : (exchange.HttpExchangeUploadInput input)]) : ChainStep
  (let
    [state upload.state]
    [pending upload.pending]
    [request upload.request]
    [interest
      (if (and
        (= upload.interest (exchange.HttpExchangeUploadInput))
        (exchange.upload-has-input? input))
        (exchange.HttpExchangeAdvance)
        upload.interest)]
    (match (gate (& state) interest)
      [(Stop reason)
        (exchange.exchange-abandon-head pending)
        (return
          (ChainStopped
            (progress (& state) (redirect.redirect-history-empty))
            (ChainDriverStopped reason)))]
      [(Proceed) unit])
    (auth.charge-operation! (&mut state.session))
    (match (exchange.exchange-upload-step
      pending
      (exchange.HttpExchangeContinue)
      input)
      [(HttpExchangeHeadPending interest next)
        (ChainUploading (ChainUpload next interest state request))]
      [(HttpExchangeInformational _ next)
        (ChainUploading
          (ChainUpload next (exchange.HttpExchangeAdvance) state request))]
      [(HttpExchangeHeadFailed error)
        (ChainStopped
          (progress (& state) (redirect.redirect-history-empty))
          (ChainUploadFailed error))]
      [(HttpExchangeResponse body) (follow-initial state (& request) body)])))