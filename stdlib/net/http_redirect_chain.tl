;# Drive an HTTP request over injected transports, following approved redirects.
;#
;# Start with a checked request and its field provenance. A nonempty or chunked
;# initial upload yields a pending owner driven by existing exchange inputs.
;# Use start-owned for a bounded source or replay factory. Owned attempts and
;# redirected exchanges run to their final head. An owned attempt can
;# authenticate from its actual request, including the initial exchange.
;# The manual start returns the initial 401 to its caller. A terminal
;# response carries its unread body.
(import stdlib.byte_buf)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.clone)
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

;: Adopt one source or the factory and capability returned together at creation.
;: NoSource permits absent and explicit-zero framing.
(defenum ChainBodyInput
  (:lifetimes input)
  (:cleanup drop-body-input)
  (ChainNoSource)
  (ChainOneShot (source.HttpBodySource input) (:owned))
  (ChainFactory
    (source.HttpBodyFactory input)
    (:owned)
    (source.HttpBodyCapability input)))

;: The last source report returned by one exchange.
(defenum ChainSourceReport
  (NoSourceReport)
  (SourceReport exchange.HttpExchangeSourceReport))

;: The outcome of retiring the replay factory.
(defenum ChainFactoryClose
  (NoFactoryClose)
  (FactoryClosed source.HttpBodyClose))

;: Counts and redirect history of the logical request. Authentication attempts
;: never add entries to redirect history.
(defstruct ChainProgress
  (history redirect.HttpRedirectHistory)
  (auth-attempts i64)
  (factory-attempts i64)
  (last-source ChainSourceReport)
  (factory-close ChainFactoryClose))

;: A rejected follow-up retains the planner's error, including replay required.
(defenum ChainFailure
  (ChainPreparationFailed exchange.HttpExchangeRejection)
  (ChainRedirectRejected redirect.HttpRedirectError)
  (ChainDriverStopped wire.AuthFailure)
  (ChainUploadFailed exchange.HttpExchangeError)
  (ChainFactoryFailed source.HttpBodyFactoryError))

;: Settings and cumulative authentication state shared by every exchange.
(defstruct ChainState
  (policy redirect.HttpRedirectPolicy (:opaque))
  (trailers policy.HttpTrailerPolicy (:opaque))
  (session auth.AuthSession (:opaque))
  (deadline ChainDeadline (:opaque))
  (callbacks auth.AuthCallbacks (:opaque))
  (upload-limits encode.HttpRequestBodyLimits (:opaque))
  (factory-attempts i64 (:opaque))
  (last-source ChainSourceReport (:opaque))
  (factory-close ChainFactoryClose (:opaque)))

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
  (match (exchange.prepare-url-request
    (http.HttpMethod
      (byte_buf.from-bytes (http.method-bytes (& request.method))))
    (& request.url)
    (http.clone-http-headers (redirect.redirect-request-headers request))
    (auth.session-exchange-limits (&mut state.session))
    (policy.clone-http-trailer-policy (& state.trailers))
    mode)
    [(HttpPrepared prepared)
      (if (redirect.same-body-plan?
        (& request.body-plan)
        (exchange.prepared-request-plan (& prepared)))
        (exchange.HttpPrepared prepared)
        (exchange.HttpPreparationRejected (exchange.HttpExchangeInvalidSource)))]
    [(HttpPreparationRejected reason) (exchange.HttpPreparationRejected reason)]))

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

;: Open exactly the destination encoded by the checked request.
(define (open-target
  [state : (& state ChainState)]
  [destination : (& url.HttpUrl)]) : wire.OpenResult
  (let
    [origin (url.http-url-origin destination)]
    [target (url.http-url-request-target destination)]
    (auth.open-for-target
      (& origin)
      (byte_buf.str-as-bytes (& target))
      (& state.callbacks))))

;: Recheck control and available fuel immediately before a fresh open.
(define (open-public
  [state : (& state ChainState)]
  [destination : (& url.HttpUrl)]
  [prepared : exchange.HttpPreparedExchange]) : wire.PublicStart
  (match (gate state (exchange.HttpExchangeAdvance))
    [(Stop reason) (wire.PublicFailed reason)]
    [(Proceed) (wire.begin-public (open-target state destination) prepared)]))

;: Report redirect, authentication and factory attempts independently.
(define (progress
  [state : (&mut ChainState)]
  [history : redirect.HttpRedirectHistory]) : ChainProgress
  (ChainProgress
    history
    (auth.attempt-count (& state.session))
    state.factory-attempts
    (replace! state.last-source (NoSourceReport))
    (replace! state.factory-close (NoFactoryClose))))

;: Retire any remaining body owner independently of the connection.
(define (retire-body [body : (ChainBodyInput input)]) : ChainFactoryClose
  (match body
    [(ChainNoSource) (NoFactoryClose)]
    [(ChainOneShot attempt)
      (let
        [_closed (source.body-close attempt)]
        (NoFactoryClose))]
    [(ChainFactory factory _)
      (FactoryClosed (source.body-factory-close factory))]))

;: Record factory retirement while retaining cumulative chain progress.
(define (retire-body!
  [state : (&mut ChainState)]
  [body : (ChainBodyInput input)]) : unit
  (match (retire-body body)
    [(FactoryClosed result) (set! state.factory-close (FactoryClosed result))]
    [(NoFactoryClose) unit]))

;: Retire the body owner before returning a terminal failure.
(define (stop-chain
  [state : (&mut ChainState)]
  [history : redirect.HttpRedirectHistory]
  [body : (ChainBodyInput input)]
  [failure : ChainFailure]) : ChainStep
  (retire-body! state body)
  (ChainStopped (progress state history) failure))

;: Select upload setup for a live source, including explicit-zero framing.
(define (sent-mode
  [state : (&mut state ChainState)]
  [request : (& redirect.HttpRedirectRequest)]
  [owner : (& (ChainBodyInput input))]) : exchange.HttpExchangeRequestMode
  (match owner
    [(ChainNoSource) (initial-mode request (clone.deep state.upload-limits))]
    [_
      (exchange.ExchangeUpload
        (redirect.body-intent (& request.body-plan))
        (clone.deep state.upload-limits))]))

;: Carry the current and approved history until the new transport is admitted.
(defenum AttemptHistory
  (CurrentHistory redirect.HttpRedirectHistory)
  (PendingRedirect redirect.HttpRedirectHistory redirect.HttpRedirectHistory))

;: A rejected open has not crossed into the next exchange.
(define (attempt-history [history : AttemptHistory] [started? : bool]) : redirect.HttpRedirectHistory
  (match history
    [(CurrentHistory current) current]
    [(PendingRedirect before after)
      (if started?
        after
        before)]))

;: What wire head will start this attempt. Sensitive storage owns its cleanup.
(defenum ChainHead
  (:cleanup drop-chain-head)
  (PublicHead exchange.HttpPreparedExchange)
  (SensitiveHead wire.AuthFrame (:owned)))

;: Verify the actual producer descriptor against the capability of its owner.
(define (capability-matches-source?
  [capability : (& (source.HttpBodyCapability replay))]
  [descriptor : (& (source.HttpBodyDescriptor input))]) : bool
  (match capability
    [(HttpBodyNoBody)
      (match (& descriptor.framing)
        [(HttpBodyNone) true]
        [_ false])]
    [(HttpBodyTrivialZero)
      (match (& descriptor.framing)
        [(HttpBodyExact 0) true]
        [_ false])]
    ;; A one-shot source has no authority to retry. Its checked plan is
    ;; matched separately before this test.
    [(HttpBodyOneShot _) true]
    [(HttpBodyReplay replay)
      (let
        [wanted (source.body-replay-descriptor replay)]
        (source.body-descriptors-eq? (& wanted) descriptor))]))

;: Plan from the request and framing recorded by the exchange. A retained
;: factory can replay only an attempt created by that same generation.
(define (plan-follow
  [owner : (& owner (ChainBodyInput input))]
  [request : (& r redirect.HttpRedirectRequest)]
  [response : (& h exchange.HttpExchangeBody)]
  [settings : (& redirect.HttpRedirectPolicy)]
  [history : (& redirect.HttpRedirectHistory)]) : redirect.HttpRedirectResult
  (unless
    (and
      (exchange.response-matches? response request)
      (redirect.same-body-plan?
        (exchange.response-request-plan response)
        (& request.body-plan)))
    (return
      (redirect.HttpRedirectRejected (redirect.HttpRedirectInvalidRequest))))
  (plan-owner-follow
    owner
    request
    (exchange.exchange-response-head response)
    (exchange.response-source-origin response)
    settings
    history))

;: Plan a response head already bound to `request` by its caller. A factory
;: replays only when `attempt` was created by that factory's generation.
(define (plan-owner-follow
  [owner : (& owner (ChainBodyInput input))]
  [request : (& r redirect.HttpRedirectRequest)]
  [head : (& h http.HttpResponseHead)]
  [attempt-origin : source.HttpBodyAttemptOrigin]
  [settings : (& redirect.HttpRedirectPolicy)]
  [history : (& redirect.HttpRedirectHistory)]) : redirect.HttpRedirectResult
  (match owner
    [(ChainFactory factory capability)
      (match (redirect.plan-redirect-with-body
        request
        (& capability)
        head
        settings
        history)
        [(HttpRedirectFreshExchange next)
          (match (& next.body-action)
            [(HttpRedirectBodyReplay token)
              (unless
                (and
                  (source.body-factory-matches-capability?
                    (& factory)
                    (& capability))
                  (source.body-attempt-origins-eq?
                    attempt-origin
                    (source.HttpBodyFactoryAttempt token)))
                (return
                  (redirect.HttpRedirectRejected
                    (redirect.HttpRedirectReplayRequired))))]
            [_ unit])
          (redirect.HttpRedirectFreshExchange next)]
        [(HttpDoNotRedirect reason) (redirect.HttpDoNotRedirect reason)]
        [(HttpRedirectRejected reason) (redirect.HttpRedirectRejected reason)])]
    [_
      (redirect.plan-redirect-with-body
        request
        (& (redirect.manual-body-capability (& request.body-plan)))
        head
        settings
        history)]))

;: Close each intermediate response before a fresh open, provider or producer call.
(define (follow
  [state : (&mut ChainState)]
  [request : (& r redirect.HttpRedirectRequest)]
  [history : redirect.HttpRedirectHistory]
  [owner : (ChainBodyInput input)]
  [response : exchange.HttpExchangeBody]) : ChainStep
  (let
    [head (exchange.exchange-response-head (& response))]
    (when
      (deadline-expired? state.deadline.expires-ms (state.deadline.now-ms))
      (exchange.exchange-abandon-body response)
      (return
        (stop-chain state history owner (ChainDriverStopped (wire.Expired)))))
    (when
      (wire.proxy-response? head)
      (exchange.exchange-abandon-body response)
      (return
        (stop-chain
          state
          history
          owner
          (ChainDriverStopped (wire.ProxyUnsupported)))))
    (match (plan-follow
      (& owner)
      request
      (& response)
      (& state.policy)
      (& history))
      [(HttpDoNotRedirect _)
        (retire-body! state owner)
        (ChainResponse (progress state history) response)]
      [(HttpRedirectRejected reason)
        (exchange.exchange-abandon-body response)
        (stop-chain state history owner (ChainRedirectRejected reason))]
      [(HttpRedirectFreshExchange next)
        (unless
          (wire.approved-redirect? (& next))
          (exchange.exchange-abandon-body response)
          (return
            (stop-chain
              state
              history
              owner
              (ChainDriverStopped (wire.TargetMismatch)))))
        (exchange.exchange-abandon-body response)
        (let
          [body
            (match (& next.body-action)
              [(or (HttpRedirectBodyDrop) (HttpRedirectBodyEmptyFixed))
                (retire-body! state owner)
                (ChainNoSource)]
              [_ owner])]
          [mode (sent-mode state (& next.request) (& body))]
          (match (prepare state (& next.request) mode)
            [(HttpPreparationRejected reason)
              (stop-chain state history body (ChainPreparationFailed reason))]
            [(HttpPrepared prepared)
              (run-attempt
                state
                (& next.request)
                (PendingRedirect history next.history)
                body
                (& next.body-action)
                (PublicHead prepared))]))])))

;: Tie authorization to the actual attempt's checked response and body capability.
(define (finish-attempt
  [state : (&mut ChainState)]
  [request : (& r redirect.HttpRedirectRequest)]
  [history : redirect.HttpRedirectHistory]
  [owner : (ChainBodyInput input)]
  [action : (& r redirect.HttpRedirectBodyAction)]
  [response : exchange.HttpExchangeBody]) : ChainStep
  (let
    [mode
      (match action
        [(HttpRedirectBodyEmptyFixed) (exchange.ExchangeEmptyFixed)]
        [_ (sent-mode state request (& owner))])]
    (match (auth.authorize
      (&mut state.session)
      request
      action
      mode
      response
      (& state.callbacks))
      [(AuthReturn stream) (follow state request history owner stream)]
      [(AuthReject reason)
        (stop-chain state history owner (ChainDriverStopped reason))]
      [(AuthRetry frame)
        (run-attempt
          state
          request
          (CurrentHistory history)
          (match action
            [(HttpRedirectBodyEmptyFixed)
              (retire-body! state owner)
              (ChainNoSource)]
            [_ owner])
          action
          (SensitiveHead frame))])))

;: Run one source attempt through the production exchange, including the
;: sensitive-head path. The descriptor belongs to this specific source.
(define (run-source
  [state : (&mut ChainState)]
  [request : (& r redirect.HttpRedirectRequest)]
  [history : AttemptHistory]
  [retained : (ChainBodyInput input)]
  [capability : (& (source.HttpBodyCapability replay))]
  [action : (& r redirect.HttpRedirectBodyAction)]
  [attempt : (source.HttpBodySource input)]
  [head : ChainHead]) : ChainStep
  (set! state.last-source (NoSourceReport))
  (let
    [descriptor (source.source-descriptor (& attempt))]
    (unless
      (and
        (source.source-fresh? (& attempt))
        (source.body-matches-plan? (& descriptor) (& request.body-plan))
        (capability-matches-source? capability (& descriptor)))
      (drop-chain-head head)
      (set!
        state.last-source
        (SourceReport (exchange.retire-unadmitted-source attempt)))
      (return
        (stop-chain
          state
          (attempt-history history false)
          retained
          (ChainDriverStopped (wire.TargetMismatch)))))
    (match (gate state (exchange.HttpExchangeAdvance))
      [(Stop reason)
        (drop-chain-head head)
        (set!
          state.last-source
          (SourceReport (exchange.retire-unadmitted-source attempt)))
        (return
          (stop-chain
            state
            (attempt-history history false)
            retained
            (ChainDriverStopped reason)))]
      [(Proceed) unit])
    (let
      [opened (open-target state (& request.url))]
      [round
        (match head
          [(PublicHead prepared)
            (auth.send-public-source
              (&mut state.session)
              opened
              prepared
              attempt
              (& state.callbacks))]
          [(SensitiveHead frame)
            (auth.send-source-approved
              (&mut state.session)
              opened
              frame
              attempt
              (& state.callbacks))])]
      (match round
        [(SourceOpenFailed reason report)
          (set! state.last-source (SourceReport report))
          (stop-chain
            state
            (attempt-history history false)
            retained
            (ChainDriverStopped reason))]
        [(SourceFailed reason)
          (stop-chain
            state
            (attempt-history history true)
            retained
            (ChainDriverStopped reason))]
        [(SourceInterrupted reason report)
          (set! state.last-source (SourceReport report))
          (stop-chain
            state
            (attempt-history history true)
            retained
            (ChainDriverStopped reason))]
        [(SourceRejected reason report)
          (set! state.last-source (SourceReport report))
          (stop-chain
            state
            (attempt-history history false)
            retained
            (ChainPreparationFailed reason))]
        [(SourceUploadFailed error report)
          (set! state.last-source (SourceReport report))
          (stop-chain
            state
            (attempt-history history true)
            retained
            (ChainUploadFailed error))]
        [(SourceResponse response report)
          (set! state.last-source (SourceReport report))
          (finish-attempt
            state
            request
            (attempt-history history true)
            retained
            action
            response)]))))

;: Create exactly one fresh source for this approved attempt, including the first.
(define (run-factory
  [state : (&mut ChainState)]
  [request : (& r redirect.HttpRedirectRequest)]
  [history : AttemptHistory]
  [factory : (source.HttpBodyFactory input)]
  [capability : (source.HttpBodyCapability input)]
  [action : (& r redirect.HttpRedirectBodyAction)]
  [head : ChainHead]) : ChainStep
  (unless
    (source.body-factory-matches-capability? (& factory) (& capability))
    (drop-chain-head head)
    (return
      (stop-chain
        state
        (attempt-history history false)
        (ChainFactory factory capability)
        (ChainFactoryFailed (source.HttpBodyFactoryWrongToken)))))
  (match (gate state (exchange.HttpExchangeAdvance))
    [(Stop reason)
      (drop-chain-head head)
      (return
        (stop-chain
          state
          (attempt-history history false)
          (ChainFactory factory capability)
          (ChainDriverStopped reason)))]
    [(Proceed) unit])
  (let
    [token
      (match action
        [(HttpRedirectBodyReplay replay) replay]
        [_ (source.body-factory-token (& factory))])]
    [before (source.body-factory-creates (& factory))]
    ;; The chain gates immediately before create and again before any open.
    ;; The synchronous recipe callback receives neither a transport nor a clock.
    (auth.charge-operation! (&mut state.session))
    (match (source.body-factory-create
      factory
      token
      (source.body-cancellation false))
      [(HttpBodyCreated retained attempt)
        (+=
          state.factory-attempts
          (- (source.body-factory-creates (& retained)) before))
        (run-source
          state
          request
          history
          (ChainFactory retained capability)
          (& capability)
          action
          attempt
          head)]
      [(HttpBodyCreateFailed retained error)
        (+=
          state.factory-attempts
          (- (source.body-factory-creates (& retained)) before))
        (drop-chain-head head)
        (stop-chain
          state
          (attempt-history history false)
          (ChainFactory retained capability)
          (if (deadline-expired?
            state.deadline.expires-ms
            (state.deadline.now-ms))
            (ChainDriverStopped (wire.Expired))
            (ChainFactoryFailed error)))])))

;: Run one approved attempt with the same owner across redirects and 401s.
(define (run-attempt
  [state : (&mut ChainState)]
  [request : (& r redirect.HttpRedirectRequest)]
  [history : AttemptHistory]
  [owner : (ChainBodyInput input)]
  [action : (& r redirect.HttpRedirectBodyAction)]
  [head : ChainHead]) : ChainStep
  (match owner
    [(ChainFactory factory capability)
      (run-factory state request history factory capability action head)]
    [(ChainOneShot attempt)
      (let
        [capability (redirect.manual-body-capability (& request.body-plan))]
        (run-source
          state
          request
          history
          (ChainNoSource)
          (& capability)
          action
          attempt
          head))]
    [(ChainNoSource)
      (let
        [round
          (match head
            [(PublicHead prepared)
              (match (open-public state (& request.url) prepared)
                [(PublicFailed reason)
                  (return
                    (ChainStopped
                      (progress state (attempt-history history false))
                      (ChainDriverStopped reason)))]
                [(PublicPending pending)
                  (auth.drive-public
                    (&mut state.session)
                    pending
                    (& state.callbacks))])]
            [(SensitiveHead frame)
              (auth.send-approved
                (&mut state.session)
                request
                frame
                (& state.callbacks))])]
        (match round
          [(RoundFailed reason)
            (ChainStopped
              (progress state (attempt-history history true))
              (ChainDriverStopped reason))]
          [(RoundResponse response)
            (finish-attempt
              state
              request
              (attempt-history history true)
              (ChainNoSource)
              action
              response)]))]))

;: Start redirect decisions from a manually driven initial request.
(define (follow-initial
  [state : ChainState]
  [request : (& r redirect.HttpRedirectRequest)]
  [response : exchange.HttpExchangeBody]) : ChainStep
  (follow
    (&mut state)
    request
    (redirect.redirect-history-empty)
    (ChainNoSource)
    response))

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
  (begin-chain
    request
    (ManualUpload)
    redirect-policy
    limits
    upload-limits
    trailers
    deadline
    callbacks))

;: Drive a caller-supplied upload from a fresh chain.
(define (start-manual
  [state : ChainState]
  [request : redirect.HttpRedirectRequest]) : ChainStep
  (let
    [progress
      (ChainProgress
        (redirect.redirect-history-empty)
        0
        0
        (NoSourceReport)
        (NoFactoryClose))]
    [mode (initial-mode (& request) (clone.deep state.upload-limits))]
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

;: Classify the initial request after checking its owned body capability.
(defenum InitialBodyAction
  (InitialBodyAllowed redirect.HttpRedirectBodyAction)
  (InitialBodyRejected))

;: Bind the initial action to the capability and checked body framing.
(define (initial-capability-action
  [plan : (& http.HttpRequestBodyPlan)]
  [capability : (& (source.HttpBodyCapability input))]) : InitialBodyAction
  (unless
    (redirect.capability-matches-plan? capability plan)
    (return (InitialBodyRejected)))
  (InitialBodyAllowed
    (match capability
      [(HttpBodyReplay replay)
        (redirect.HttpRedirectBodyReplay (source.body-replay-token replay))]
      [(HttpBodyTrivialZero) (redirect.HttpRedirectBodyEmptyFixed)]
      [_ (redirect.HttpRedirectBodyNone)])))

;: Validate the initial body ownership before preparing the request.
(define (initial-body-action
  [request : (& r redirect.HttpRedirectRequest)]
  [owner : (& owner (ChainBodyInput input))]) : InitialBodyAction
  (match owner
    [(ChainFactory _ capability)
      (initial-capability-action (& request.body-plan) capability)]
    [(ChainOneShot _)
      (InitialBodyAllowed
        (match (& request.body-plan)
          [(HttpRequestPlanFixed 0) (redirect.HttpRedirectBodyEmptyFixed)]
          [_ (redirect.HttpRedirectBodyNone)]))]
    [(ChainNoSource)
      (match (& request.body-plan)
        [(HttpRequestPlanNone)
          (InitialBodyAllowed (redirect.HttpRedirectBodyNone))]
        [(HttpRequestPlanFixed 0)
          (InitialBodyAllowed (redirect.HttpRedirectBodyEmptyFixed))]
        [_ (InitialBodyRejected)])]))

;: Drive an owned body source or replay factory over this logical request.
(define (start-owned
  [request : redirect.HttpRedirectRequest]
  [body : (ChainBodyInput input)]
  [redirect-policy : redirect.HttpRedirectPolicy]
  [limits : auth.DriverLimits]
  [upload-limits : encode.HttpRequestBodyLimits]
  [trailers : policy.HttpTrailerPolicy]
  [deadline : ChainDeadline]
  [callbacks : auth.AuthCallbacks]) : ChainStep
  (begin-chain
    request
    (OwnedUpload body)
    redirect-policy
    limits
    upload-limits
    trailers
    deadline
    callbacks))

;: Choose how to supply the initial request body.
(defenum ChainUploadInput
  (:lifetimes input)
  (:cleanup drop-upload-input)
  (ManualUpload)
  (OwnedUpload (ChainBodyInput input) (:owned)))

;: Keep the live chain state inside the driver across all recursive sends.
(define (begin-chain
  [request : redirect.HttpRedirectRequest]
  [input : (ChainUploadInput input)]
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
    [history (redirect.redirect-history-empty)]
    [session
      (match (auth.new-session limits)
        [(SessionReady session) session]
        [(BadSessionLimits)
          (let
            [close
              (match input
                [(ManualUpload) (NoFactoryClose)]
                [(OwnedUpload body) (retire-body body)])]
            (return
              (ChainStopped
                (ChainProgress history 0 0 (NoSourceReport) close)
                (ChainDriverStopped (wire.InvalidLimits)))))])]
    [state
      (ChainState
        redirect-policy
        trailers
        session
        deadline
        callbacks
        upload-limits
        0
        (NoSourceReport)
        (NoFactoryClose))]
    [body
      (match input
        [(ManualUpload) (return (start-manual state request))]
        [(OwnedUpload body) body])]
    [action
      (match (initial-body-action (& request) (& body))
        [(InitialBodyAllowed action) action]
        [(InitialBodyRejected)
          (return
            (stop-chain
              (&mut state)
              history
              body
              (ChainPreparationFailed (exchange.HttpExchangeInvalidSource))))])]
    [mode (sent-mode (&mut state) (& request) (& body))]
    (match (prepare (&mut state) (& request) mode)
      [(HttpPreparationRejected reason)
        (stop-chain (&mut state) history body (ChainPreparationFailed reason))]
      [(HttpPrepared prepared)
        (run-attempt
          (&mut state)
          (& request)
          (CurrentHistory history)
          body
          (& action)
          (PublicHead prepared))])))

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
            (progress (&mut state) (redirect.redirect-history-empty))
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
          (progress (&mut state) (redirect.redirect-history-empty))
          (ChainUploadFailed error))]
      [(HttpExchangeResponse body) (follow-initial state (& request) body)])))