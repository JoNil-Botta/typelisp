;# Bounded synchronous request body sources for the incremental HTTP encoder.
;# Each successful fill commits bytes to caller scratch. Keep those bytes
;# until the encoder consumes them and keep its frame until the transport
;# accepts it. Close the source on every abandoned exchange.
;#
;# Usage: `(import stdlib.net.http_body_source)`.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.net.http_types as http)
(import stdlib.net.http_trailer_policy as policy)

;: The request plan's framing and its independently typed chunked authorization.
(defenum HttpBodyFraming
  (:lifetimes input)
  (HttpBodyNone)
  (HttpBodyExact i64)
  (HttpBodyChunked
    http.HttpChunkedAuthorization
    (& input http.HttpHeaderNameSet)))

;: Per-attempt caps. The fill count includes the positive EOF probe.
(defstruct HttpBodySourceLimits
  (max-bytes i64)
  (max-fill-calls i64)
  (max-fill-bytes i64)
  (trailers http.HttpHeadLimits))

;: Copyable policy metadata. Chunked metadata retains the checked name-set loan.
(defstruct HttpBodyDescriptor
  (:lifetimes input)
  (framing (HttpBodyFraming input))
  (limits HttpBodySourceLimits)
  (sensitivity http.HttpHeaderSensitivity))

;: Conservative per-attempt defaults. Callers may choose different finite caps.
(define (default-source-limits) : HttpBodySourceLimits
  (HttpBodySourceLimits 1073741824 1048576 65536 (http.default-head-limits)))

;: Pin the framing of a plan already validated by the request head codec.
(define (body-descriptor
  [plan : (& input http.HttpRequestBodyPlan)]
  [limits : HttpBodySourceLimits]
  [sensitivity : http.HttpHeaderSensitivity]) : (HttpBodyDescriptor input)
  (HttpBodyDescriptor
    (match plan
      [(HttpRequestPlanNone) (HttpBodyNone)]
      [(HttpRequestPlanFixed length) (HttpBodyExact length)]
      [(HttpRequestPlanChunked authorization names)
        (HttpBodyChunked authorization names)])
    limits
    sensitivity))

;: Check the descriptor before adopting a producer or serializing its request.
(define (body-descriptor-valid? [descriptor : (& (HttpBodyDescriptor input))]) : bool
  (and
    (>= descriptor.limits.max-bytes 0)
    (> descriptor.limits.max-fill-calls 0)
    (> descriptor.limits.max-fill-bytes 0)
    (http.head-limits-valid? (& descriptor.limits.trailers))
    (match (& descriptor.framing)
      [(HttpBodyNone) true]
      [(HttpBodyExact length)
        (and (>= length 0) (<= length descriptor.limits.max-bytes))]
      [(HttpBodyChunked _ names) (http.header-name-set-valid? names)])))

;: Match framing, including set equality for normalized trailer declarations.
(define (body-matches-plan?
  [descriptor : (& (HttpBodyDescriptor input))]
  [plan : (& http.HttpRequestBodyPlan)]) : bool
  (and
    (body-descriptor-valid? descriptor)
    (match (& descriptor.framing)
      [(HttpBodyNone)
        (match plan
          [(HttpRequestPlanNone) true]
          [_ false])]
      [(HttpBodyExact wanted)
        (match plan
          [(HttpRequestPlanFixed length) (= length wanted)]
          [_ false])]
      [(HttpBodyChunked _ wanted)
        (match plan
          [(HttpRequestPlanChunked _ names)
            (and
              (http.header-name-set-valid? names)
              (body-name-sets-eq? wanted names))]
          [_ false])])))

;: Payload and terminal progress without content or implementation addresses.
(defstruct HttpBodySourceCounts
  (produced i64)
  (fills i64)
  (finalizes i64)
  (closes i64))

;: Stable explicit disposition. Nonzero provider codes are application-defined.
(defenum HttpBodyClose
  (:must-use)
  (HttpBodyClosed)
  (HttpBodyAlreadyClosed)
  (HttpBodyCloseError u16))

;: Producers return initialized bytes, EOF, cancellation, or a bounded code.
(defenum HttpBodyProducerFill
  (:must-use)
  (HttpBodyProduced i64)
  (HttpBodyEndReady)
  (HttpBodyProducerCanceled)
  (HttpBodyProducerFailure u16))

;: Producer's one terminal result. The ordered trailer list moves to the source.
(defenum HttpBodyProducerFinish
  (:must-use)
  (HttpBodyProducerTrailers http.HttpHeaders)
  (HttpBodyFinalizeCanceled)
  (HttpBodyFinalizeFailure u16))

;: Script data can describe a large generated stream in a fixed number of steps.
;: Runs may be partitioned by scratch capacity. Explicit short runs delimit fills.
(defenum HttpBodyScriptStep
  (HttpBodyScriptRun u8 i64)
  (HttpBodyScriptEnd)
  (HttpBodyScriptCancel)
  (HttpBodyScriptFailure u16))

;: Immutable terminal script. An attempt clones validated ordered trailers once.
(defstruct HttpBodyScript
  (:lifetimes input)
  (steps (& input (Slice HttpBodyScriptStep)))
  (finish (& input HttpBodyProducerFinish))
  (close-code u16))

;: Untyped callback contexts are confined to the unsafe adoption API.
(defstruct HttpBodyCustom
  (:opaque)
  (context i64)
  (fill (-> i64 (&mut bytes) HttpBodyProducerFill))
  (finish (-> i64 HttpBodyProducerFinish))
  (close (-> i64 u16)))

;: Checked borrow, script cursor recipe, or exclusively adopted custom context.
(defenum HttpBodyBackend
  (:lifetimes input)
  (:opaque)
  (BodyBackendEmpty)
  (BodyBackendBytes (& input bytes))
  (BodyBackendScript (HttpBodyScript input))
  (BodyBackendCustom HttpBodyCustom)
  (BodyBackendClosed))

;: Filling permits progress. Ending permits only finalization or close.
(defenum HttpBodyPhase
  (BodyFilling)
  (BodyEnding)
  (BodyClosed))

;: Release a detached state once. Poisoning precedes explicit cleanup.
(define (release-body-backend [backend : (HttpBodyBackend input)]) : HttpBodyClose
  (let
    [code : u16
      (match backend
        [(BodyBackendClosed) (return (HttpBodyAlreadyClosed))]
        [(BodyBackendScript script) script.close-code]
        [(BodyBackendCustom custom) (custom.close custom.context)]
        [_ (cast 0 : u16)])]
    (if (= code (cast 0 : u16))
      (HttpBodyClosed)
      (HttpBodyCloseError code))))

;: Lexical cleanup releases a still-live backend on normal and recoverable exits.
(define (cleanup-body-backend [backend : (HttpBodyBackend input)]) : unit
  (let
    [_closed (release-body-backend backend)]
    unit))

;: Factory provenance carried by a created attempt.
(defenum HttpBodyAttemptOrigin
  (HttpBodyIndependentAttempt)
  (HttpBodyFactoryAttempt HttpBodyReplayToken))

;: Compare the provenance of two attempts without exposing factory generations.
(define (body-attempt-origins-eq?
  [a : HttpBodyAttemptOrigin]
  [b : HttpBodyAttemptOrigin]) : bool
  (match a
    [(HttpBodyIndependentAttempt)
      (match b
        [(HttpBodyIndependentAttempt) true]
        [_ false])]
    [(HttpBodyFactoryAttempt token)
      (match b
        [(HttpBodyFactoryAttempt other) (body-replay-token-eq? token other)]
        [_ false])]))

;: One move-only attempt. All borrows remain live through lexical cleanup.
(defstruct HttpBodySource
  (:lifetimes input)
  (:cleanup cleanup-body-source)
  (descriptor (HttpBodyDescriptor input) (:opaque))
  (backend (HttpBodyBackend input) (:opaque) (:cleanup cleanup-body-backend))
  (phase HttpBodyPhase (:opaque))
  (counts HttpBodySourceCounts (:opaque))
  (script-index i64 (:opaque))
  (script-offset i64 (:opaque))
  (origin HttpBodyAttemptOrigin (:opaque)))

;: Inspect the provenance recorded at creation of this source.
(define (body-source-origin [attempt : (& (HttpBodySource input))]) : HttpBodyAttemptOrigin
  (match (& attempt.origin)
    [(HttpBodyIndependentAttempt) (HttpBodyIndependentAttempt)]
    [(HttpBodyFactoryAttempt token) (HttpBodyFactoryAttempt token)]))

;: Stable failures carry no body, trailer values, or provider text.
(defenum HttpBodySourceError
  (HttpBodyInvalidDescriptor)
  (HttpBodyInvalidScratch)
  (HttpBodyWrongPhase)
  (HttpBodyFillLimit)
  (HttpBodyByteLimit)
  (HttpBodyInvalidCount)
  (HttpBodyUnderproduced)
  (HttpBodyOverproduced)
  (HttpBodyUnexpectedTrailers)
  (HttpBodyInvalidTrailers policy.HttpTrailerError)
  (HttpBodyCanceled)
  (HttpBodyFillError u16)
  (HttpBodyFinalizeError u16))

;: A newly adopted attempt or a rejection with its cleanup disposition.
(defenum HttpBodySourceNew
  (:must-use)
  (:lifetimes input)
  (:cleanup cleanup-body-source-new)
  (HttpBodySourceReady (HttpBodySource input) (:owned))
  (HttpBodySourceRejected HttpBodySourceError HttpBodyClose))

;: Validate the descriptor before publishing the adopted backend.
(define (open-body-source
  [descriptor : (HttpBodyDescriptor input)]
  [backend : (HttpBodyBackend input)]) : (HttpBodySourceNew input)
  (if (body-descriptor-valid? (& descriptor))
    (HttpBodySourceReady
      (HttpBodySource
        descriptor
        backend
        (BodyFilling)
        (HttpBodySourceCounts 0 0 0 0)
        0
        0
        (HttpBodyIndependentAttempt)))
    (HttpBodySourceRejected
      (HttpBodyInvalidDescriptor)
      (release-body-backend backend))))

;: Construct the allocation-free, trivially recreatable no-body or exact-zero attempt.
(define (body-empty [descriptor : (HttpBodyDescriptor input)]) : (HttpBodySourceNew
    input)
  (match (& descriptor.framing)
    [(HttpBodyNone) (open-body-source descriptor (BodyBackendEmpty))]
    [(HttpBodyExact 0) (open-body-source descriptor (BodyBackendEmpty))]
    [_
      (HttpBodySourceRejected
        (HttpBodyInvalidDescriptor)
        (HttpBodyAlreadyClosed))]))

;: Construct a known-length source tied to the same immutable byte range until close.
(define (body-bytes
  [data : (& input bytes)]
  [limits : HttpBodySourceLimits]
  [sensitivity : http.HttpHeaderSensitivity]) : (HttpBodySourceNew input)
  (open-body-source
    (HttpBodyDescriptor
      (HttpBodyExact (buf.bytes-length data))
      limits
      sensitivity)
    (BodyBackendBytes data)))

;: Only nonempty exact or chunked requests need a stateful producer.
(define (body-requires-producer? [descriptor : (& (HttpBodyDescriptor input))]) : bool
  (match (& descriptor.framing)
    [(HttpBodyNone) false]
    [(HttpBodyExact 0) false]
    [_ true]))

;: Reserve no-body and exact-zero framing for trivially recreatable adapters.
(define (open-producing-body-source
  [descriptor : (HttpBodyDescriptor input)]
  [backend : (HttpBodyBackend input)]) : (HttpBodySourceNew input)
  (if (body-requires-producer? (& descriptor))
    (open-body-source descriptor backend)
    (HttpBodySourceRejected
      (HttpBodyInvalidDescriptor)
      (release-body-backend backend))))

;: Construct a hermetic one-shot attempt with its own cursor.
(define (body-script
  [descriptor : (HttpBodyDescriptor input)]
  [script : (HttpBodyScript input)]) : (HttpBodySourceNew input)
  (open-producing-body-source descriptor (BodyBackendScript script)))

;: Transfer a raw producer once, including on rejected construction. Context
;: must remain valid and exclusively owned until close. Callbacks are serialized
;: and synchronous, must honor scratch bounds and initialization, and retain no
;: borrow. Finish may transfer only trailer storage within the descriptor's
;: limits. Close releases the context even on error. Keep it valid until close.
(unsafe
  (define (body-custom
    [descriptor : (HttpBodyDescriptor input)]
    [context : i64]
    [fill : (-> i64 (&mut bytes) HttpBodyProducerFill)]
    [finish : (-> i64 HttpBodyProducerFinish)]
    [close : (-> i64 u16)]) : (HttpBodySourceNew input)
    (open-producing-body-source
      descriptor
      (BodyBackendCustom (HttpBodyCustom context fill finish close)))))

;: Return copyable policy metadata without borrowing this particular attempt.
(define (source-descriptor [source : (& input (HttpBodySource input))]) : (HttpBodyDescriptor
    input)
  source.descriptor)

;: A source must be unused when transferred into a fresh exchange.
(define (source-fresh? [source : (& (HttpBodySource input))]) : bool
  (and
    (= source.counts.fills 0)
    (match source.phase
      [(BodyFilling) true]
      [_ false])))

;: EOF was accepted and the live source awaits finalization or close.
(define (source-awaits-finish? [source : (& (HttpBodySource input))]) : bool
  (match source.phase
    [(BodyEnding) true]
    [_ false]))

;: Snapshot cumulative work and committed bytes.
(define (source-counts [source : (& (HttpBodySource input))]) : HttpBodySourceCounts
  (HttpBodySourceCounts
    source.counts.produced
    source.counts.fills
    source.counts.finalizes
    source.counts.closes))

;: Detach the backend before cleanup so repeated disposal is harmless.
(define (poison-body-source! [source : (&mut (HttpBodySource input))]) : HttpBodyClose
  (match source.phase
    [(BodyClosed) (HttpBodyAlreadyClosed)]
    [_
      (set! source.phase (BodyClosed))
      (set! source.counts.closes 1)
      (release-body-backend (replace! source.backend (BodyBackendClosed)))]))

;: Abort consumes the attempt and skips terminal trailer production.
(define (body-close [source : (HttpBodySource input)]) : HttpBodyClose
  (with ([live source cleanup-body-source]) (poison-body-source! (&mut live))))

;: A cancellation probe checks before and after each producer operation.
;: Polling must be synchronous and cannot reenter the source or factory.
(defstruct HttpBodyCancellation
  (context i64 (:opaque))
  (check (-> i64 bool) (:opaque)))

;: Translate the constant probe context into the caller's cancellation decision.
(define (constant-cancellation [context : i64]) : bool
  (!= context 0))

;: Use the caller's current cancellation decision when no dynamic probe is needed.
(define (body-cancellation [canceled : bool]) : HttpBodyCancellation
  (HttpBodyCancellation
    (if canceled
      1
      0)
    constant-cancellation))

;: The context must remain valid across the enclosing synchronous operation.
(unsafe
  (define (body-cancellation-custom [context : i64] [check : (-> i64 bool)]) : HttpBodyCancellation
    (HttpBodyCancellation context check)))

;: A source fill makes bounded positive progress, reports EOF, or closes on failure.
(defenum HttpBodyFill
  (:must-use)
  (HttpBodyFillOk i64)
  (HttpBodyFillEnd)
  (HttpBodyFillErr HttpBodySourceError HttpBodyClose))

;: Preserve the fill failure alongside the outcome of closing the source.
(define (source-fill-error
  [source : (&mut (HttpBodySource input))]
  [error : HttpBodySourceError]) : HttpBodyFill
  (HttpBodyFillErr error (poison-body-source! source)))

;: Clear discarded scratch. Exchange code must also clear sensitive committed
;: bytes when they are no longer needed, including on interrupted writes.
(define (body-wipe! [output : (&mut bytes)]) : unit
  (for [index (iterator.range 0 (buf.bytes-mut-length output))]
    (buf.bytes-set! output index (cast 0 : u8))))

;: Clear the uncommitted extent when the descriptor marks it sensitive.
(define (source-wipe-uncommitted!
  [sensitivity : http.HttpHeaderSensitivity]
  [output : (&mut bytes)]) : unit
  (match sensitivity
    [(HttpHeaderSensitive) (body-wipe! output)]
    [_ unit]))

(unsafe
  (define (dispatch-body-fill
    [source : (&mut (HttpBodySource input))]
    [output : (&mut output bytes)]
    [capacity : i64]) : HttpBodyProducerFill
    (match (& source.backend)
      [(BodyBackendEmpty) (HttpBodyEndReady)]
      [(BodyBackendBytes data)
        (let
          [count : i64
            (math.i64-min
              capacity
              (- (buf.bytes-length data) source.counts.produced))]
          (if (= count 0)
            (HttpBodyEndReady)
            (begin
              (for [index (iterator.range 0 count)]
                (buf.bytes-set!
                  output
                  index
                  (buf.bytes-ref data (+ source.counts.produced index))))
              (HttpBodyProduced count))))]
      [(BodyBackendScript script)
        (if (>= source.script-index (length script.steps))
          (HttpBodyEndReady)
          (match (array-ref script.steps source.script-index)
            [(HttpBodyScriptRun byte remaining)
              (let
                [count : i64
                  (math.i64-min capacity (- remaining source.script-offset))]
                (when
                  (> count 0)
                  (for [index (iterator.range 0 count)]
                    (buf.bytes-set! output index byte))
                  (set! source.script-offset (+ source.script-offset count))
                  (when
                    (= source.script-offset remaining)
                    (set! source.script-offset 0)
                    (set! source.script-index (+ source.script-index 1))))
                (HttpBodyProduced count))]
            [(HttpBodyScriptEnd) (HttpBodyEndReady)]
            [(HttpBodyScriptCancel) (HttpBodyProducerCanceled)]
            [(HttpBodyScriptFailure code) (HttpBodyProducerFailure code)]))]
      [(BodyBackendCustom custom)
        (let
          [prefix (buf.bytes-mut-slice-view output 0 capacity)]
          (custom.fill custom.context prefix))]
      [(BodyBackendClosed) (HttpBodyProducerFailure (cast 0 : u16))])))

;: Fill caller-owned, empty staging. The source retains no scratch borrow.
;: A positive result commits exactly that prefix. On sensitive fills, discarded
;: bytes are cleared within the offered prefix. No fill follows explicit end.
(define (body-fill!
  [source : (&mut (HttpBodySource input))]
  [output : (&mut output bytes)]
  [cancel : HttpBodyCancellation]) : HttpBodyFill
  (let
    [exact : i64
      (match (& source.descriptor.framing)
        [(HttpBodyNone) 0]
        [(HttpBodyExact length) length]
        [(HttpBodyChunked _ _) -1])]
    [produced : i64 source.counts.produced]
    [available : i64 (buf.bytes-mut-length output)]
    [capacity : i64
      (math.i64-min available source.descriptor.limits.max-fill-bytes)]
    (match source.phase
      [(BodyFilling) unit]
      [_ (return (source-fill-error source (HttpBodyWrongPhase)))])
    (when
      (<= available 0)
      (return (source-fill-error source (HttpBodyInvalidScratch))))
    (when
      (cancel.check cancel.context)
      (return (source-fill-error source (HttpBodyCanceled))))
    (when
      (>= source.counts.fills source.descriptor.limits.max-fill-calls)
      (return (source-fill-error source (HttpBodyFillLimit))))
    (let
      [left : i64
        (-
          (if (< exact 0)
            source.descriptor.limits.max-bytes
            exact)
          produced)]
      ;; At the cap permit a one-byte probe for explicit end.
      [offered : i64 (math.i64-min capacity (math.i64-max 1 left))]
      [sensitivity : http.HttpHeaderSensitivity
        (match (& source.descriptor)
          [(fields sensitivity) sensitivity])]
      (set! source.counts.fills (+ source.counts.fills 1))
      (let
        [step
          (unsafe
            (dispatch-body-fill source output offered))]
        [error : HttpBodySourceError
          (cond
            [(cancel.check cancel.context) (HttpBodyCanceled)]
            [else
              (match step
                [(HttpBodyProducerCanceled) (HttpBodyCanceled)]
                [(HttpBodyProducerFailure code) (HttpBodyFillError code)]
                [(HttpBodyEndReady)
                  (if (and (>= exact 0) (< produced exact))
                    (HttpBodyUnderproduced)
                    (begin
                      (source-wipe-uncommitted!
                        sensitivity
                        (buf.bytes-mut-slice-view output 0 offered))
                      (set! source.phase (BodyEnding))
                      (return (HttpBodyFillEnd))))]
                [(HttpBodyProduced count)
                  (cond
                    [(or (<= count 0) (> count offered)) (HttpBodyInvalidCount)]
                    [(> count left)
                      (if (>= exact 0)
                        (HttpBodyOverproduced)
                        (HttpBodyByteLimit))]
                    [else
                      (source-wipe-uncommitted!
                        sensitivity
                        (buf.bytes-mut-slice-view
                          output
                          count
                          (- offered count)))
                      (set! source.counts.produced (+ produced count))
                      (return (HttpBodyFillOk count))])])])]
        (source-wipe-uncommitted!
          sensitivity
          (buf.bytes-mut-slice-view output 0 offered))
        (source-fill-error source error)))))

;: A terminal trailer list with no implicit formatting path.
(defstruct HttpBodyTrailers
  (fields http.HttpHeaders (:opaque)))

;: Borrow the validated ordered list for the encoder's finish input.
(define (body-trailer-fields [trailers : (& output HttpBodyTrailers)]) : (&
    output
    http.HttpHeaders)
  (& trailers.fields))

;: Clear finalized trailer values when the exchange releases its staging.
(define (wipe-body-trailers! [trailers : (&mut HttpBodyTrailers)]) : unit
  (for [index (iterator.range 0 trailers.fields.len)]
    (body-wipe!
      (buf.as-mut-bytes
        (&mut (array-ref trailers.fields.slots index).value.bytes)))))

;: The close result accompanies either terminal outcome.
(defenum HttpBodyFinish
  (:must-use)
  (HttpBodyFinished HttpBodyTrailers HttpBodyClose)
  (HttpBodyFinishErr HttpBodySourceError HttpBodyClose))

;: Preserve the terminal failure alongside the outcome of closing the source.
(define (source-finish-error
  [source : (&mut (HttpBodySource input))]
  [error : HttpBodySourceError]) : HttpBodyFinish
  (HttpBodyFinishErr error (poison-body-source! source)))

;: Represent an empty terminal list with zero field capacity.
(define (empty-body-trailers) : http.HttpHeaders
  (http.HttpHeaders (__tl_make-array http.HttpHeaderField 0) 0))

;: Check storage extents before the shared policy borrows typed field bytes.
(define (body-trailers-storage-valid? [fields : (& fields http.HttpHeaders)]) : bool
  (for [index (iterator.range 0 fields.len)]
    (let
      [field : (& fields http.HttpHeaderField)
        (& (array-ref fields.slots index))]
      (when
        (or
          (< field.name.bytes.len 0)
          (> field.name.bytes.len (array-length field.name.bytes.slots))
          (< field.value.bytes.len 0)
          (> field.value.bytes.len (array-length field.value.bytes.slots)))
        (return false))))
  true)

;: Apply the shared request trailer policy to the fields admitted by framing.
(define (body-trailers-valid
  [source : (& (HttpBodySource input))]
  [fields : (& fields http.HttpHeaders)]
  [rules : (& policy.HttpTrailerPolicy)]) : policy.HttpTrailerValidationResult
  (match (& source.descriptor.framing)
    [(HttpBodyChunked _ names)
      (if (and
        (>= fields.len 0)
        (<= fields.len (array-length fields.slots))
        (<= fields.len source.descriptor.limits.trailers.max-fields)
        (not (body-trailers-storage-valid? fields)))
        (policy.HttpTrailerValidationErr
          (policy.HttpTrailerError
            (policy.HttpTrailerInvalidFieldCollection)
            0
            0))
        (policy.validate-request-trailer-fields
          rules
          fields
          names
          (& source.descriptor.limits.trailers)))]
    [_
      (if (= fields.len 0)
        (policy.HttpTrailerValidationOk)
        (policy.HttpTrailerValidationErr
          (policy.HttpTrailerError
            (policy.HttpTrailerInvalidFieldCollection)
            0
            0)))]))

;: Copy the validated live fields in order into a bounded terminal list.
(define (copy-script-trailers [fields : (& fields http.HttpHeaders)]) : http.HttpHeaders
  (let
    [copy : http.HttpHeaders (empty-body-trailers)]
    (for [index (iterator.range 0 fields.len)]
      (let
        [field : (& fields http.HttpHeaderField)
          (& (array-ref fields.slots index))]
        (http.headers-push!
          (&mut copy)
          (http.HttpHeaderField
            (http.HttpHeaderName
              (buf.from-bytes (http.header-name-bytes (& field.name))))
            (http.HttpHeaderValue
              (buf.from-bytes (http.header-value-bytes (& field.value))))
            (http.header-field-sensitivity field)))))
    copy))

;: Validated terminal fields or a stable source error, before source cleanup.
(defenum HttpBodyPreparedFinish
  (:must-use)
  (BodyPreparedTrailers http.HttpHeaders)
  (BodyPreparedFinishError HttpBodySourceError))

(unsafe
  (define (dispatch-body-finish
    [source : (& (HttpBodySource input))]
    [rules : (& policy.HttpTrailerPolicy)]) : HttpBodyPreparedFinish
    (let
      [result : HttpBodyProducerFinish
        (match (& source.backend)
          [(BodyBackendCustom custom) (custom.finish custom.context)]
          [(BodyBackendScript script)
            (match script.finish
              [(HttpBodyProducerTrailers fields)
                (match (body-trailers-valid source fields rules)
                  [(HttpTrailerValidationOk)
                    (return
                      (BodyPreparedTrailers (copy-script-trailers fields)))]
                  [(HttpTrailerValidationErr error)
                    (return
                      (BodyPreparedFinishError (HttpBodyInvalidTrailers error)))])]
              [(HttpBodyFinalizeCanceled) (HttpBodyFinalizeCanceled)]
              [(HttpBodyFinalizeFailure code) (HttpBodyFinalizeFailure code)])]
          [_ (HttpBodyProducerTrailers (empty-body-trailers))])]
      (match result
        [(HttpBodyFinalizeCanceled)
          (BodyPreparedFinishError (HttpBodyCanceled))]
        [(HttpBodyFinalizeFailure code)
          (BodyPreparedFinishError (HttpBodyFinalizeError code))]
        [(HttpBodyProducerTrailers fields)
          (match (body-trailers-valid source (& fields) rules)
            [(HttpTrailerValidationOk) (BodyPreparedTrailers fields)]
            [(HttpTrailerValidationErr error)
              (match (& source.descriptor.framing)
                [(HttpBodyChunked _ _)
                  (BodyPreparedFinishError (HttpBodyInvalidTrailers error))]
                [_ (BodyPreparedFinishError (HttpBodyUnexpectedTrailers))])])]))))

;: Finalize once after EOF. The context is closed even when finalization fails.
;: Keep the returned trailers until the encoder accepts finish input.
(define (body-finish!
  [source : (&mut (HttpBodySource input))]
  [rules : (& policy.HttpTrailerPolicy)]
  [cancel : HttpBodyCancellation]) : HttpBodyFinish
  (match source.phase
    [(BodyEnding)
      (when
        (cancel.check cancel.context)
        (return (source-finish-error source (HttpBodyCanceled))))
      (set! source.counts.finalizes 1)
      (let
        [result
          (unsafe
            (dispatch-body-finish source rules))]
        (when
          (cancel.check cancel.context)
          (match result
            [(BodyPreparedTrailers fields)
              (let
                [trailers (HttpBodyTrailers fields)]
                (wipe-body-trailers! (&mut trailers)))]
            [_ unit])
          (return (source-finish-error source (HttpBodyCanceled))))
        (match result
          [(BodyPreparedFinishError error) (source-finish-error source error)]
          [(BodyPreparedTrailers fields)
            (HttpBodyFinished
              (HttpBodyTrailers fields)
              (poison-body-source! source))]))]
    [_ (source-finish-error source (HttpBodyWrongPhase))]))

;: A process-unique factory generation. Copyable and opaque to policy callers.
(defstruct HttpBodyReplayToken
  (generation i64 (:opaque)))

;: Compare opaque factory generations without exposing their numeric values.
(define (body-replay-token-eq?
  [a : HttpBodyReplayToken]
  [b : HttpBodyReplayToken]) : bool
  (= a.generation b.generation))

;: A copyable token and its factory-pinned metadata. Only a factory can pair them.
(defstruct HttpBodyReplayPolicy
  (:lifetimes input)
  (token HttpBodyReplayToken (:opaque))
  (descriptor (HttpBodyDescriptor input) (:opaque)))

;: Route an approved attempt back to the factory that supplied this policy.
(define (body-replay-token [replay : (HttpBodyReplayPolicy input)]) : HttpBodyReplayToken
  replay.token)

;: Read the framing and work limits pinned by the replay factory.
(define (body-replay-descriptor [replay : (HttpBodyReplayPolicy input)]) : (HttpBodyDescriptor
    input)
  replay.descriptor)

;: Body policy can carry a replay token and descriptor without invoking a producer.
;: HttpBodyTrivialZero denotes exact-length-zero framing and carries no descriptor.
(defenum HttpBodyCapability
  (:lifetimes input)
  (HttpBodyNoBody)
  (HttpBodyTrivialZero)
  (HttpBodyOneShot (HttpBodyDescriptor input))
  (HttpBodyReplay (HttpBodyReplayPolicy input)))

;: Policy evidence for an empty or one-shot request.
(define (body-one-shot [descriptor : (HttpBodyDescriptor input)]) : (HttpBodyCapability
    input)
  (match (& descriptor.framing)
    [(HttpBodyNone) (HttpBodyNoBody)]
    [(HttpBodyExact 0) (HttpBodyTrivialZero)]
    [_ (HttpBodyOneShot descriptor)]))

;: Raw context and cleanup for an exclusively adopted replay factory.
(defstruct HttpBodyCustomFactory
  (:opaque)
  (context i64)
  (close (-> i64 u16)))

;: Replay recipe retained across attempts, with a closed sentinel.
(defenum HttpBodyFactoryBackend
  (:lifetimes input)
  (:opaque)
  (BodyFactoryBytes (& input bytes))
  (BodyFactoryScript (HttpBodyScript input))
  (BodyFactoryCustom
    HttpBodyCustomFactory
    (-> i64 (HttpBodyDescriptor input) (HttpBodySourceNew input)))
  (BodyFactoryClosed))

;: Release a detached replay recipe and report its cleanup disposition.
(define (release-factory-backend [backend : (HttpBodyFactoryBackend input)]) : HttpBodyClose
  (match backend
    [(BodyFactoryClosed) (HttpBodyAlreadyClosed)]
    [(BodyFactoryCustom custom _)
      (let
        [code : u16 (custom.close custom.context)]
        (if (= code (cast 0 : u16))
          (HttpBodyClosed)
          (HttpBodyCloseError code)))]
    [_ (HttpBodyClosed)]))

;: Run lexical cleanup for a still-live replay recipe.
(define (cleanup-factory-backend [backend : (HttpBodyFactoryBackend input)]) : unit
  (let
    [_closed (release-factory-backend backend)]
    unit))

;: Serialized move-only owner of one pinned replay recipe and its attempt budget.
(defstruct HttpBodyFactory
  (:lifetimes input)
  (:cleanup cleanup-body-factory)
  (descriptor (HttpBodyDescriptor input) (:opaque))
  (backend
    (HttpBodyFactoryBackend input)
    (:opaque)
    (:cleanup cleanup-factory-backend))
  (generation i64 (:opaque))
  (creates i64 (:opaque))
  (max-creates i64 (:opaque)))

;: Replay admission and create failures, including applicable cleanup outcomes.
(defenum HttpBodyFactoryError
  (HttpBodyFactoryInvalid)
  (HttpBodyFactoryWrongToken)
  (HttpBodyFactoryCreateLimit)
  (HttpBodyFactoryCanceled)
  (HttpBodyFactorySourceError HttpBodySourceError HttpBodyClose)
  (HttpBodyFactorySourceMismatch HttpBodyClose HttpBodyClose))

;: A new factory and its pinned policy, or rejection and cleanup disposition.
(defenum HttpBodyFactoryNew
  (:must-use)
  (:lifetimes input)
  (:cleanup cleanup-body-factory-new)
  (HttpBodyFactoryReady
    (HttpBodyFactory input)
    (:owned)
    (HttpBodyCapability input))
  (HttpBodyFactoryRejected HttpBodyFactoryError HttpBodyClose))

;: Writable static cell whose generation is accessed through atomics.
(defstruct HttpBodyGenerationCounter
  (:opaque)
  (last i64))

;: Last generation issued to a replay factory in this process.
(define factory-generation-counter : HttpBodyGenerationCounter
  (HttpBodyGenerationCounter 0))

;: Allocate a generation without wraparound, including under concurrent creation.
(define (next-factory-generation) : i64
  (unsafe
    (let
      [cell (ptr-addr-of factory-generation-counter.last)]
      [generation : i64 (atomic-load cell)]
      (while (< generation 9223372036854775807)
        (let
          [next : i64 (+ generation 1)]
          [previous : i64 (atomic-cas! cell generation next)]
          (when (= previous generation) (return next))
          (set! generation previous)))
      0)))

;: Validate the recipe and creation budget before assigning its generation.
(define (open-body-factory
  [descriptor : (HttpBodyDescriptor input)]
  [backend : (HttpBodyFactoryBackend input)]
  [max-creates : i64]) : (HttpBodyFactoryNew input)
  (let
    [generation : i64
      (if (and
        (> max-creates 0)
        (body-descriptor-valid? (& descriptor))
        (or
          (body-requires-producer? (& descriptor))
          (match (& backend)
            [(BodyFactoryBytes _) true]
            [_ false])))
        (next-factory-generation)
        0)]
    (if (= generation 0)
      (HttpBodyFactoryRejected
        (HttpBodyFactoryInvalid)
        (release-factory-backend backend))
      (HttpBodyFactoryReady
        (HttpBodyFactory descriptor backend generation 0 max-creates)
        (match (& descriptor.framing)
          [(HttpBodyNone) (HttpBodyNoBody)]
          [(HttpBodyExact 0) (HttpBodyTrivialZero)]
          [_
            (HttpBodyReplay
              (HttpBodyReplayPolicy (HttpBodyReplayToken generation) descriptor))])))))

;: Recreate the same immutable byte range with a fresh cursor on every attempt.
(define (body-bytes-factory
  [data : (& input bytes)]
  [limits : HttpBodySourceLimits]
  [sensitivity : http.HttpHeaderSensitivity]
  [max-creates : i64]) : (HttpBodyFactoryNew input)
  (open-body-factory
    (HttpBodyDescriptor
      (HttpBodyExact (buf.bytes-length data))
      limits
      sensitivity)
    (BodyFactoryBytes data)
    max-creates))

;: Recreate the same script and ordered terminal trailers with a fresh cursor.
(define (body-script-factory
  [descriptor : (HttpBodyDescriptor input)]
  [script : (HttpBodyScript input)]
  [max-creates : i64]) : (HttpBodyFactoryNew input)
  (open-body-factory descriptor (BodyFactoryScript script) max-creates))

;: Adopt a serialized replay recipe. The callback must return an independently
;: owned attempt every time, including on the first create. All successful
;: attempts must produce identical octets and ordered trailers. Mutable
;: contexts cannot alias each other or the factory. A source must remain
;: independently usable and cleanable after factory cleanup.
(unsafe
  (define (body-custom-factory
    [descriptor : (HttpBodyDescriptor input)]
    [context : i64]
    [create : (-> i64 (HttpBodyDescriptor input) (HttpBodySourceNew input))]
    [close : (-> i64 u16)]
    [max-creates : i64]) : (HttpBodyFactoryNew input)
    (open-body-factory
      descriptor
      (BodyFactoryCustom (HttpBodyCustomFactory context close) create)
      max-creates)))

;: Obtain the factory's policy token. Create performs the generation check.
(define (body-factory-token [factory : (& (HttpBodyFactory input))]) : HttpBodyReplayToken
  (HttpBodyReplayToken factory.generation))

;: Check that the capability published at construction belongs to this recipe.
;: Trivial framing does not carry a generation.
(define (body-factory-matches-capability?
  [factory : (& (HttpBodyFactory input))]
  [capability : (& (HttpBodyCapability evidence))]) : bool
  (and
    (> factory.generation 0)
    (match capability
      [(HttpBodyNoBody)
        (match (& factory.descriptor.framing)
          [(HttpBodyNone) true]
          [_ false])]
      [(HttpBodyTrivialZero)
        (match (& factory.descriptor.framing)
          [(HttpBodyExact 0) true]
          [_ false])]
      [(HttpBodyReplay replay)
        (and
          (body-replay-token-eq?
            (body-replay-token replay)
            (body-factory-token factory))
          (let
            [descriptor (body-replay-descriptor replay)]
            (body-descriptors-eq? (& descriptor) (& factory.descriptor))))]
      [_ false])))

;: Count callback attempts, including failures that produced no publishable source.
(define (body-factory-creates [factory : (& (HttpBodyFactory input))]) : i64
  factory.creates)

;: Invalidate the generation and detach the recipe before cleaning it up.
(define (poison-body-factory! [factory : (&mut (HttpBodyFactory input))]) : HttpBodyClose
  (set! factory.generation 0)
  (release-factory-backend (replace! factory.backend (BodyFactoryClosed))))

;: Close the factory independently of any attempts already created.
(define (body-factory-close [factory : (HttpBodyFactory input)]) : HttpBodyClose
  (with
    ([live factory cleanup-body-factory])
    (poison-body-factory! (&mut live))))

;: Compare two validated normalized declarations without depending on order.
(define (body-name-sets-eq?
  [a : (& http.HttpHeaderNameSet)]
  [b : (& http.HttpHeaderNameSet)]) : bool
  (and
    (= a.len b.len)
    (let
      [index : i64 0]
      (while (< index a.len)
        (unless
          (http.header-name-set-contains? b (http.header-name-set-ref a index))
          (return false))
        (set! index (+ index 1)))
      true)))

;: Check that a created attempt preserves all factory-pinned metadata.
(define (body-descriptors-eq?
  [a : (& (HttpBodyDescriptor left))]
  [b : (& (HttpBodyDescriptor right))]) : bool
  (and
    (= a.limits.max-bytes b.limits.max-bytes)
    (= a.limits.max-fill-calls b.limits.max-fill-calls)
    (= a.limits.max-fill-bytes b.limits.max-fill-bytes)
    (= a.limits.trailers.max-total-bytes b.limits.trailers.max-total-bytes)
    (= a.limits.trailers.max-line-bytes b.limits.trailers.max-line-bytes)
    (= a.limits.trailers.max-fields b.limits.trailers.max-fields)
    (= a.limits.trailers.max-name-bytes b.limits.trailers.max-name-bytes)
    (= a.limits.trailers.max-value-bytes b.limits.trailers.max-value-bytes)
    (policy.trailer-sensitivity-eq?
      (match a
        [(fields sensitivity) sensitivity])
      (match b
        [(fields sensitivity) sensitivity]))
    (match (& a.framing)
      [(HttpBodyNone)
        (match (& b.framing)
          [(HttpBodyNone) true]
          [_ false])]
      [(HttpBodyExact wanted)
        (match (& b.framing)
          [(HttpBodyExact length) (= length wanted)]
          [_ false])]
      [(HttpBodyChunked _ wanted)
        (match (& b.framing)
          [(HttpBodyChunked _ names) (body-name-sets-eq? wanted names)]
          [_ false])])))

;: Create returns the serialized owner plus one attempt, or the owner plus a
;: stable error. The source and factory can close independently in either order.
(defenum HttpBodyFactoryStep
  (:must-use)
  (:lifetimes input)
  (:cleanup cleanup-body-factory-step)
  (HttpBodyCreated
    (HttpBodyFactory input)
    (:owned)
    (HttpBodySource input)
    (:owned))
  (HttpBodyCreateFailed (HttpBodyFactory input) (:owned) HttpBodyFactoryError))

;: Instantiate a new attempt from a recipe using the factory's descriptor.
(define (dispatch-body-create
  [backend : (HttpBodyFactoryBackend input)]
  [descriptor : (HttpBodyDescriptor input)]) : (HttpBodySourceNew input)
  (match backend
    [(BodyFactoryBytes data)
      (open-body-source descriptor (BodyBackendBytes data))]
    [(BodyFactoryScript script)
      (open-producing-body-source descriptor (BodyBackendScript script))]
    [(BodyFactoryCustom custom create) (create custom.context descriptor)]
    [(BodyFactoryClosed)
      (HttpBodySourceRejected (HttpBodyWrongPhase) (HttpBodyAlreadyClosed))]))

;: Validate the token and budget before each create, including the first one.
;: A mismatched attempt is closed before the factory is poisoned and closed.
(define (body-factory-create
  [factory : (HttpBodyFactory input)]
  [token : HttpBodyReplayToken]
  [cancel : HttpBodyCancellation]) : (HttpBodyFactoryStep input)
  (cond
    [(or (= factory.generation 0) (!= token.generation factory.generation))
      (HttpBodyCreateFailed factory (HttpBodyFactoryWrongToken))]
    [(>= factory.creates factory.max-creates)
      (HttpBodyCreateFailed factory (HttpBodyFactoryCreateLimit))]
    [(cancel.check cancel.context)
      (HttpBodyCreateFailed factory (HttpBodyFactoryCanceled))]
    [else
      (set! factory.creates (+ factory.creates 1))
      (match (dispatch-body-create factory.backend factory.descriptor)
        [(HttpBodySourceRejected error cleanup)
          (HttpBodyCreateFailed
            factory
            (if (cancel.check cancel.context)
              (HttpBodyFactorySourceError (HttpBodyCanceled) cleanup)
              (HttpBodyFactorySourceError error cleanup)))]
        [(HttpBodySourceReady source)
          (let
            [canceled? : bool (cancel.check cancel.context)]
            [fresh? : bool
              (and
                (= source.counts.fills 0)
                (match source.phase
                  [(BodyFilling) true]
                  [_ false])
                (body-descriptors-eq?
                  (& source.descriptor)
                  (& factory.descriptor)))]
            (cond
              [(not fresh?)
                (let
                  [attempt-cleanup (body-close source)]
                  [factory-cleanup (poison-body-factory! (&mut factory))]
                  (HttpBodyCreateFailed
                    factory
                    (HttpBodyFactorySourceMismatch
                      attempt-cleanup
                      factory-cleanup)))]
              [canceled?
                (let
                  [cleanup (body-close source)]
                  (HttpBodyCreateFailed
                    factory
                    (HttpBodyFactorySourceError (HttpBodyCanceled) cleanup)))]
              [else
                (set! source.origin (HttpBodyFactoryAttempt token))
                (HttpBodyCreated factory source)]))])]))