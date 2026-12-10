;# Incremental HTTP/1.1 response-body framing.
;#
;# Pass the checked response head's body plan to body-decoder-new.
;# For a chunked plan, prepare http_trailer.response-trailer-parser-new
;# with the head's normalized trailer names and the application's policy, then
;# pass its successful parser to body-decoder-new-chunked.
;#
;# Move the decoder into body-decoder-feed with a borrowed byte slice.
;# Read each nonempty Data view with body-data-view. After its last use,
;# take the continuation with body-data-resume and advance the input by
;# exactly consumed.
;# The final fixed Data may already have a complete disposition. Complete
;# means the remainder of the slice belongs to the caller. Use
;# body-decoder-into-completion to take the ordered trailers and final totals.
;#
;# Deliver transport events with body-decoder-finish. Complete and failed
;# decoders preserve their result on later calls. The exchange layer owns
;# transport I/O, suffix routing, and the final connection reuse decision.
;# Body data is borrowed directly, while only approved trailer metadata is
;# retained. Chunk-size and extension lines are parsed without byte scratch.
;#
;# This fixed-length feed borrows the body and leaves the following bytes in
;# the original buffer.
;#
;# ```typelisp run
;# ;; doctest-exit: 0
;# (import stdlib.byte_buf)
;# (import stdlib.net.http_body_decode as body)
;# (import stdlib.net.http_types as http)
;#
;# (define (main) : i64
;#   (let
;#     [wire : String "abcNEXT"]
;#     (match (body.body-decoder-new
;#       (http.HttpResponsePlanFixed 3)
;#       (body.HttpBodyPlainTransport)
;#       (body.default-body-decode-limits))
;#       [(HttpBodyDecoderNewOk decoder)
;#         (let
;#           [fed : (body.HttpBodyFeed wire)
;#             (body.body-decoder-feed decoder (byte_buf.str-as-bytes (& wire)))]
;#           (match fed.step
;#             [(HttpBodyData data)
;#               (if (and (= fed.consumed 3)
;#                        (= (byte_buf.bytes-length (body.body-data-view (& data))) 3))
;#                 (match (body.body-decoder-disposition (& (body.body-data-resume data)))
;#                   [(HttpBodyReuseEligibleComplete) 0]
;#                   [_ 1])
;#                 1)]
;#             [_ 1]))]
;#       [_ 1])))
;# ```
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.math)
(import stdlib.net.http_trailer)
(import stdlib.net.http_types)

;: Unlimited decoded bytes or a finite nonnegative maximum.
(defenum HttpBodyTotalLimit
  (HttpBodyTotalUnlimited)
  (HttpBodyTotalAtMost i64))

;: The scratch budget applies to chunk-line storage, which uses zero bytes.
;: The prepared parser has its own independent trailer scratch/metadata bounds.
(defstruct HttpBodyDecodeLimits
  (max-step-bytes i64)
  (total HttpBodyTotalLimit)
  (max-scratch-bytes i64))

;: The size-line length includes CRLF. Extension budgets include everything
;: after the digits and before CRLF, including BWS and separators.
(defstruct HttpBodyChunkLimits
  (max-size-digits i64)
  (max-size-line-bytes i64)
  (max-chunk-extension-bytes i64)
  (max-total-extension-bytes i64)
  (max-data-chunks i64))

;: Transport kind determines the valid way to close a close-delimited body.
(defenum HttpBodyTransport
  (HttpBodyPlainTransport)
  (HttpBodyTlsTransport))

;: OrderlyEof is a plain orderly close. Report missing TLS closure alerts
;: separately from authenticated close_notify and TLS fatal/error alerts.
(defenum HttpBodyTerminalSignal
  (HttpBodyOrderlyEof)
  (HttpBodyTlsCloseNotify)
  (HttpBodyTlsIncompleteClose)
  (HttpBodyTlsAlert)
  (HttpBodyReset)
  (HttpBodyTimeout)
  (HttpBodyCancelled)
  (HttpBodyIoFailure))

;: Framing mode selected by the checked response plan.
(defenum HttpBodyMode
  (HttpBodyModeNone)
  (HttpBodyModeFixed)
  (HttpBodyModeCloseDelimited)
  (HttpBodyModeChunked))

;: Framing phase in which the first error occurred.
(defenum HttpBodyPhase
  (HttpBodyPhaseInit)
  (HttpBodyPhaseFeed)
  (HttpBodyPhaseTerminal)
  (HttpBodyPhaseChunkSize)
  (HttpBodyPhaseChunkExtension)
  (HttpBodyPhaseChunkSizeLf)
  (HttpBodyPhaseChunkData)
  (HttpBodyPhaseChunkDataCr)
  (HttpBodyPhaseChunkDataLf)
  (HttpBodyPhaseTrailers))

;: Stable framing, resource, and transport failure categories.
(defenum HttpBodyErrorKind
  (HttpBodyInvalidLimits)
  (HttpBodyInvalidFixedLength)
  (HttpBodyUnsupportedTransferCoding http_types.HttpWireFraming)
  (HttpBodyChunkedRequiresTrailerParser)
  (HttpBodyUnexpectedChunkPlan)
  (HttpBodyTrailerParserNotFresh)
  (HttpBodyFixedLengthExceedsTotal)
  (HttpBodyTotalExceeded)
  (HttpBodyCounterOverflow)
  (HttpBodyInvalidTerminalSignal HttpBodyTerminalSignal)
  (HttpBodyIncomplete HttpBodyTerminalSignal)
  (HttpBodyInvalidChunkSize)
  (HttpBodyChunkSizeOverflow)
  (HttpBodyChunkDigitsExceeded)
  (HttpBodyChunkSizeLineExceeded)
  (HttpBodyInvalidChunkExtension)
  (HttpBodyChunkExtensionExceeded)
  (HttpBodyTotalExtensionExceeded)
  (HttpBodyTooManyChunks)
  (HttpBodyInvalidChunkTerminator)
  (HttpBodyTrailerFailure http_trailer.HttpResponseTrailerError))

;: Offset is relative to the body start. Wire totals include framing and
;: inspected failing framing bytes. Limit failures before data exposure leave
;: those data bytes unconsumed.
(defstruct HttpBodyDecodeError
  (kind HttpBodyErrorKind)
  (mode HttpBodyMode)
  (phase HttpBodyPhase)
  (offset i64)
  (wire-consumed i64)
  (decoded i64))

(clone.gen-clone HttpBodyDecodeError)

(clone.gen-clone HttpBodyMode)

;: Connection disposition of a completed body at codec level.
(defenum HttpBodyCompletionKind
  (HttpBodyReuseEligible)
  (HttpBodyMustClose))

;: Final wire and decoded counts with the separately retained ordered trailers.
(defstruct HttpBodyCompletion
  (kind HttpBodyCompletionKind)
  (wire-consumed i64)
  (decoded i64)
  (trailers http_types.HttpHeaders))

;: Current codec disposition with the original error for an incomplete body.
(defenum HttpBodyDisposition
  (HttpBodyOpen)
  (HttpBodyReuseEligibleComplete)
  (HttpBodyMustCloseComplete)
  (HttpBodyPoisonedIncomplete HttpBodyDecodeError))

;: Streaming grammar positions in an ignored chunk extension.
(defenum HttpBodyExtensionPhase
  (ExtBeforeSemicolon)
  (ExtBeforeName)
  (ExtName)
  (ExtAfterNameBws)
  (ExtBeforeValue)
  (ExtTokenValue)
  (ExtQuotedValue)
  (ExtQuotedPair)
  (ExtAfterQuote)
  (ExtEnd)
  (ExtInvalid))

(clone.gen-clone HttpBodyExtensionPhase)

;: Active framing position or a stable terminal outcome.
(defenum HttpBodyDecoderState
  (HttpBodyStateFixed)
  (HttpBodyStateCloseDelimited)
  (HttpBodyStateChunkSize)
  (HttpBodyStateChunkExtension HttpBodyExtensionPhase)
  (HttpBodyStateChunkSizeLf)
  (HttpBodyStateChunkData)
  (HttpBodyStateChunkDataCr)
  (HttpBodyStateChunkDataLf)
  (HttpBodyStateTrailers)
  (HttpBodyStateComplete HttpBodyCompletionKind)
  (HttpBodyStateFailed HttpBodyDecodeError))

;: Ownership of the prepared parser and, on success, its retained fields.
(defenum HttpBodyTrailerState
  (HttpBodyNoTrailers)
  (HttpBodyTrailerParser http_trailer.HttpResponseTrailerParser)
  (HttpBodyTrailerFields http_types.HttpHeaders))

;: Internal counters and framing state owned exclusively by the decoder.
(defstruct HttpBodyCursor
  (mode HttpBodyMode (:opaque))
  (transport HttpBodyTransport (:opaque))
  (limits HttpBodyDecodeLimits (:opaque))
  (chunk-limits HttpBodyChunkLimits (:opaque))
  (wire-consumed i64 (:opaque))
  (decoded i64 (:opaque))
  (remaining i64 (:opaque))
  (digits i64 (:opaque))
  (line-bytes i64 (:opaque))
  (extension-bytes i64 (:opaque))
  (total-extension-bytes i64 (:opaque))
  (data-chunks i64 (:opaque))
  (state HttpBodyDecoderState (:opaque))
  (trailers HttpBodyTrailerState (:opaque)))

;: Opaque incremental decoder that owns framing state and trailer metadata.
(defstruct HttpBodyDecoder
  (cursor HttpBodyCursor (:opaque)))

;: Validated decoder or a construction failure at wire offset zero.
(defenum HttpBodyDecoderNewResult
  (:must-use)
  (HttpBodyDecoderNewOk HttpBodyDecoder)
  (HttpBodyDecoderNewErr HttpBodyDecodeError))

;: A nonempty input view and the decoder continuation held until its last use.
(defstruct HttpBodyDataStep
  (:lifetimes input)
  (view (& input bytes) (:opaque))
  (decoder HttpBodyDecoder (:opaque)))

;: Borrow the nonempty view for at most the lifetime of the step and input.
(define (body-data-view [data : (& input (HttpBodyDataStep input))]) : (&
    input
    bytes)
  data.view)

;: Resume after the last use of the view.
(define (body-data-resume [data : (HttpBodyDataStep input)]) : HttpBodyDecoder
  data.decoder)

;: Exactly one outcome from a feed, with its decoder or data continuation.
(defenum HttpBodyStep
  (:must-use)
  (:lifetimes input)
  (HttpBodyNeedInput HttpBodyDecoder)
  (HttpBodyData (HttpBodyDataStep input))
  (HttpBodyComplete HttpBodyDecoder)
  (HttpBodyError HttpBodyDecoder HttpBodyDecodeError))

;: The exact consumed prefix and typed outcome of one feed.
(defstruct HttpBodyFeed
  (:lifetimes input)
  (consumed i64)
  (step (HttpBodyStep input)))

;: Terminal outcome after delivering a transport event.
(defenum HttpBodyFinishResult
  (:must-use)
  (HttpBodyFinishComplete HttpBodyDecoder)
  (HttpBodyFinishErr HttpBodyDecoder HttpBodyDecodeError))

;: Consuming extraction of the final counts and ordered trailers.
(defenum HttpBodyCompletionResult
  (:must-use)
  (HttpBodyCompletionOk HttpBodyCompletion)
  (HttpBodyCompletionUnavailable HttpBodyDecoder))

;: Internal outcome of scanning one byte of chunk framing.
(defenum HttpBodyFramingByteResult
  (:must-use)
  (HttpBodyFramingByteOk)
  (HttpBodyFramingByteErr HttpBodyErrorKind HttpBodyPhase))

;: 64 KiB per borrowed view, unlimited decoded bytes, and zero chunk-line scratch.
(define (default-body-decode-limits) : HttpBodyDecodeLimits
  (HttpBodyDecodeLimits 65536 (HttpBodyTotalUnlimited) 0))

;: Default bounds for digits, line bytes, extensions, and nonzero data chunks.
(define (default-body-chunk-limits) : HttpBodyChunkLimits
  (HttpBodyChunkLimits 32 8192 8189 65536 1048576))

;: Largest representable wire or decoded count.
(define (body-counter-max) : i64
  9223372036854775807)

;: Validate the output step bound, total cap, and scratch budget.
(define (body-decode-limits-valid? [limits : (& HttpBodyDecodeLimits)]) : bool
  (and
    (> limits.max-step-bytes 0)
    (>= limits.max-scratch-bytes 0)
    (match limits.total
      [(HttpBodyTotalUnlimited) true]
      [(HttpBodyTotalAtMost cap) (>= cap 0)])))

;: Validate the chunk resource bounds before publishing the decoder.
(define (body-chunk-limits-valid? [limits : (& HttpBodyChunkLimits)]) : bool
  (and
    (>= limits.max-size-line-bytes 3)
    (> limits.max-size-digits 0)
    (<= limits.max-size-digits (- limits.max-size-line-bytes 2))
    (>= limits.max-chunk-extension-bytes 0)
    (<= limits.max-chunk-extension-bytes (- limits.max-size-line-bytes 3))
    (>= limits.max-total-extension-bytes 0)
    (> limits.max-data-chunks 0)))

;: Map a typed plan to the framing mode reported in diagnostics.
(define (body-plan-mode [plan : http_types.HttpResponseBodyPlan]) : HttpBodyMode
  (match plan
    [(HttpResponsePlanFixed _) (HttpBodyModeFixed)]
    [(HttpResponsePlanChunked) (HttpBodyModeChunked)]
    [(HttpResponsePlanCloseDelimited) (HttpBodyModeCloseDelimited)]
    [(HttpResponsePlanUnsupportedTransferCoding framing)
      (match framing
        [(HttpWireChunked) (HttpBodyModeChunked)]
        [(HttpWireCloseDelimited) (HttpBodyModeCloseDelimited)])]
    [_ (HttpBodyModeNone)]))

;: Report an initial failure before the decoder consumes input.
(define (body-decoder-init-error
  [kind : HttpBodyErrorKind]
  [mode : HttpBodyMode]) : HttpBodyDecoderNewResult
  (HttpBodyDecoderNewErr
    (HttpBodyDecodeError kind mode (HttpBodyPhaseInit) 0 0 0)))

;: Validate base framing before accepting input. A zero fixed length, no-body
;: plan, or approved tunnel handoff starts complete.
(define (body-decoder-new
  [plan : http_types.HttpResponseBodyPlan]
  [transport : HttpBodyTransport]
  [limits : HttpBodyDecodeLimits]) : HttpBodyDecoderNewResult
  (let
    [mode : HttpBodyMode (body-plan-mode plan)]
    (unless
      (body-decode-limits-valid? (& limits))
      (return (body-decoder-init-error (HttpBodyInvalidLimits) mode)))
    (let
      [remaining : i64 0]
      [state : HttpBodyDecoderState
        (match plan
          [(HttpResponsePlanFixed length)
            (when
              (< length 0)
              (return
                (body-decoder-init-error (HttpBodyInvalidFixedLength) mode)))
            (match limits.total
              [(HttpBodyTotalAtMost cap)
                (when
                  (> length cap)
                  (return
                    (body-decoder-init-error
                      (HttpBodyFixedLengthExceedsTotal)
                      mode)))]
              [_ unit])
            (set! remaining length)
            (if (= length 0)
              (HttpBodyStateComplete (HttpBodyReuseEligible))
              (HttpBodyStateFixed))]
          [(HttpResponsePlanCloseDelimited) (HttpBodyStateCloseDelimited)]
          [(HttpResponsePlanChunked)
            (return
              (body-decoder-init-error
                (HttpBodyChunkedRequiresTrailerParser)
                mode))]
          [(HttpResponsePlanUnsupportedTransferCoding framing)
            (return
              (body-decoder-init-error
                (HttpBodyUnsupportedTransferCoding framing)
                mode))]
          [_ (HttpBodyStateComplete (HttpBodyReuseEligible))])]
      (HttpBodyDecoderNewOk
        (HttpBodyDecoder
          (HttpBodyCursor
            mode
            transport
            limits
            (default-body-chunk-limits)
            0
            0
            remaining
            0
            0
            0
            0
            0
            state
            (HttpBodyNoTrailers)))))))

;: Validate chunk framing limits and take a fresh prepared trailer parser.
(define (body-decoder-new-chunked
  [plan : http_types.HttpResponseBodyPlan]
  [transport : HttpBodyTransport]
  [limits : HttpBodyDecodeLimits]
  [chunk-limits : HttpBodyChunkLimits]
  [parser : http_trailer.HttpResponseTrailerParser]) : HttpBodyDecoderNewResult
  (match plan
    [(HttpResponsePlanChunked)
      (cond
        [(not
            (and
              (body-decode-limits-valid? (& limits))
              (body-chunk-limits-valid? (& chunk-limits))))
          (body-decoder-init-error
            (HttpBodyInvalidLimits)
            (HttpBodyModeChunked))]
        [(not (http_trailer.response-trailer-parser-fresh? (& parser)))
          (body-decoder-init-error
            (HttpBodyTrailerParserNotFresh)
            (HttpBodyModeChunked))]
        [else
          (HttpBodyDecoderNewOk
            (HttpBodyDecoder
              (HttpBodyCursor
                (HttpBodyModeChunked)
                transport
                limits
                chunk-limits
                0
                0
                0
                0
                0
                0
                0
                0
                (HttpBodyStateChunkSize)
                (HttpBodyTrailerParser parser))))])]
    [(HttpResponsePlanUnsupportedTransferCoding framing)
      (body-decoder-init-error
        (HttpBodyUnsupportedTransferCoding framing)
        (body-plan-mode plan))]
    [_
      (body-decoder-init-error
        (HttpBodyUnexpectedChunkPlan)
        (body-plan-mode plan))]))

;: Codec-level completion and reuse eligibility. Apply transport and connection
;: policy before handing a transport to its next exchange.
(define (body-decoder-disposition [decoder : (& HttpBodyDecoder)]) : HttpBodyDisposition
  (match decoder.cursor.state
    [(HttpBodyStateFailed failure)
      (HttpBodyPoisonedIncomplete (clone-http-body-decode-error failure))]
    [(HttpBodyStateComplete (HttpBodyReuseEligible))
      (HttpBodyReuseEligibleComplete)]
    [(HttpBodyStateComplete (HttpBodyMustClose)) (HttpBodyMustCloseComplete)]
    [_ (HttpBodyOpen)]))

;: Total consumed body wire bytes, including chunk framing and trailers.
(define (body-decoder-wire-consumed [decoder : (& HttpBodyDecoder)]) : i64
  decoder.cursor.wire-consumed)

;: Total representation bytes delivered to the caller.
(define (body-decoder-decoded [decoder : (& HttpBodyDecoder)]) : i64
  decoder.cursor.decoded)

;: Authoritative remaining bytes for a fixed or absent body.
(defenum HttpBodyRemaining
  (HttpBodyKnownRemaining i64)
  (HttpBodyUnknownRemaining))

;: Chunked and close-delimited bodies have no known total remaining length.
(define (body-decoder-remaining [decoder : (& HttpBodyDecoder)]) : HttpBodyRemaining
  (match decoder.cursor.mode
    [(HttpBodyModeNone) (HttpBodyKnownRemaining 0)]
    [(HttpBodyModeFixed) (HttpBodyKnownRemaining decoder.cursor.remaining)]
    [_ (HttpBodyUnknownRemaining)]))

;: Take trailers in wire order and the final totals from a completed decoder.
(define (body-decoder-into-completion [decoder : HttpBodyDecoder]) : HttpBodyCompletionResult
  (match decoder.cursor.state
    [(HttpBodyStateComplete kind)
      (HttpBodyCompletionOk
        (HttpBodyCompletion
          kind
          decoder.cursor.wire-consumed
          decoder.cursor.decoded
          (match decoder.cursor.trailers
            [(HttpBodyTrailerFields fields) fields]
            [_ (http_types.headers-empty)])))]
    [_ (HttpBodyCompletionUnavailable decoder)]))

;: Resolve the current framing phase for a diagnostic.
(define (body-phase [decoder : (& HttpBodyCursor)] [fallback : HttpBodyPhase]) : HttpBodyPhase
  (match decoder.state
    [(HttpBodyStateChunkSize) (HttpBodyPhaseChunkSize)]
    [(HttpBodyStateChunkExtension _) (HttpBodyPhaseChunkExtension)]
    [(HttpBodyStateChunkSizeLf) (HttpBodyPhaseChunkSizeLf)]
    [(HttpBodyStateChunkData) (HttpBodyPhaseChunkData)]
    [(HttpBodyStateChunkDataCr) (HttpBodyPhaseChunkDataCr)]
    [(HttpBodyStateChunkDataLf) (HttpBodyPhaseChunkDataLf)]
    [(HttpBodyStateTrailers) (HttpBodyPhaseTrailers)]
    [_ fallback]))

;: Record the first failure and release any trailer state.
(define (body-fail!
  [decoder : (&mut HttpBodyCursor)]
  [kind : HttpBodyErrorKind]
  [phase : HttpBodyPhase]
  [offset : i64]) : HttpBodyDecodeError
  (let
    [failure : HttpBodyDecodeError
      (HttpBodyDecodeError
        kind
        (clone-http-body-mode (& decoder.mode))
        phase
        offset
        decoder.wire-consumed
        decoder.decoded)]
    (set! decoder.state (HttpBodyStateFailed failure))
    (set! decoder.trailers (HttpBodyNoTrailers))
    failure))

;: Check whether a prospective decoded count fits the remaining allowance.
(define (body-total-exceeded? [decoder : (& HttpBodyCursor)] [count : i64]) : bool
  (match decoder.limits.total
    [(HttpBodyTotalAtMost cap) (> count (- cap decoder.decoded))]
    [_ false]))

;: Decode an ASCII hex digit or return -1 for any other byte.
(define (body-hex-digit [code : i64]) : i64
  (cond
    [(and (>= code 48) (<= code 57)) (- code 48)]
    [(and (>= code 65) (<= code 70)) (- code 55)]
    [(and (>= code 97) (<= code 102)) (- code 87)]
    [else -1]))

;: RFC 9112 section 7.1.1 and RFC 9110 section 5.6.4. A BWS run
;: commits to another separator or to the equals sign.
(define (body-extension-next [phase : HttpBodyExtensionPhase] [byte : u8]) : HttpBodyExtensionPhase
  (let
    [code : i64 (cast byte : i64)]
    [bws : bool (or (= code 32) (= code 9))]
    (match phase
      [(ExtBeforeSemicolon)
        (cond [bws phase] [(= code 59) (ExtBeforeName)] [else (ExtInvalid)])]
      [(ExtBeforeName)
        (cond
          [bws phase]
          [(http_types.token-byte? byte) (ExtName)]
          [else (ExtInvalid)])]
      [(ExtName)
        (cond
          [(http_types.token-byte? byte) phase]
          [(= code 61) (ExtBeforeValue)]
          [bws (ExtAfterNameBws)]
          [(= code 59) (ExtBeforeName)]
          [(= code 13) (ExtEnd)]
          [else (ExtInvalid)])]
      [(ExtAfterNameBws)
        (cond
          [bws phase]
          [(= code 61) (ExtBeforeValue)]
          [(= code 59) (ExtBeforeName)]
          [else (ExtInvalid)])]
      [(ExtBeforeValue)
        (cond
          [bws phase]
          [(= code 34) (ExtQuotedValue)]
          [(http_types.token-byte? byte) (ExtTokenValue)]
          [else (ExtInvalid)])]
      [(ExtTokenValue)
        (cond
          [(http_types.token-byte? byte) phase]
          [bws (ExtBeforeSemicolon)]
          [(= code 59) (ExtBeforeName)]
          [(= code 13) (ExtEnd)]
          [else (ExtInvalid)])]
      [(ExtQuotedValue)
        (cond
          [(= code 34) (ExtAfterQuote)]
          [(= code 92) (ExtQuotedPair)]
          [(or (= code 9) (and (>= code 32) (!= code 127))) phase]
          [else (ExtInvalid)])]
      [(ExtQuotedPair)
        (if (or (= code 9) (and (>= code 32) (!= code 127)))
          (ExtQuotedValue)
          (ExtInvalid))]
      [(ExtAfterQuote)
        (cond
          [bws (ExtBeforeSemicolon)]
          [(= code 59) (ExtBeforeName)]
          [(= code 13) (ExtEnd)]
          [else (ExtInvalid)])]
      [_ (ExtInvalid)])))

;: Report an error while scanning chunk-size digits.
(define (body-size-error [kind : HttpBodyErrorKind]) : HttpBodyFramingByteResult
  (HttpBodyFramingByteErr kind (HttpBodyPhaseChunkSize)))

;: Apply one extension transition and enforce both extension budgets.
(define (body-extension-byte!
  [decoder : (&mut HttpBodyCursor)]
  [next : HttpBodyExtensionPhase]) : HttpBodyFramingByteResult
  (match next
    [(ExtInvalid)
      (HttpBodyFramingByteErr
        (HttpBodyInvalidChunkExtension)
        (HttpBodyPhaseChunkExtension))]
    [(ExtEnd)
      (set! decoder.state (HttpBodyStateChunkSizeLf))
      (HttpBodyFramingByteOk)]
    [_
      (cond
        [(>=
            decoder.extension-bytes
            decoder.chunk-limits.max-chunk-extension-bytes)
          (HttpBodyFramingByteErr
            (HttpBodyChunkExtensionExceeded)
            (HttpBodyPhaseChunkExtension))]
        [(>=
            decoder.total-extension-bytes
            decoder.chunk-limits.max-total-extension-bytes)
          (HttpBodyFramingByteErr
            (HttpBodyTotalExtensionExceeded)
            (HttpBodyPhaseChunkExtension))]
        [else
          (set! decoder.extension-bytes (+ decoder.extension-bytes 1))
          (set!
            decoder.total-extension-bytes
            (+ decoder.total-extension-bytes 1))
          (set! decoder.state (HttpBodyStateChunkExtension next))
          (HttpBodyFramingByteOk)])]))

;: Accumulate one bounded size digit or advance into extensions or line end.
(define (body-size-byte! [decoder : (&mut HttpBodyCursor)] [code : i64]) : HttpBodyFramingByteResult
  (let
    [digit : i64 (body-hex-digit code)]
    (cond
      [(>= digit 0)
        (cond
          [(>= decoder.digits decoder.chunk-limits.max-size-digits)
            (body-size-error (HttpBodyChunkDigitsExceeded))]
          [(> decoder.remaining (/ (- (body-counter-max) digit) 16))
            (body-size-error (HttpBodyChunkSizeOverflow))]
          [else
            (set! decoder.remaining (+ (* decoder.remaining 16) digit))
            (set! decoder.digits (+ decoder.digits 1))
            (HttpBodyFramingByteOk)])]
      [(= decoder.digits 0) (body-size-error (HttpBodyInvalidChunkSize))]
      [(= code 13)
        (set! decoder.state (HttpBodyStateChunkSizeLf))
        (HttpBodyFramingByteOk)]
      [(= code 59) (body-extension-byte! decoder (ExtBeforeName))]
      [(or (= code 9) (= code 32))
        (body-extension-byte! decoder (ExtBeforeSemicolon))]
      [else (body-size-error (HttpBodyInvalidChunkSize))])))

;: Validate the line ending and preflight the declared data or enter trailers.
(define (body-size-lf! [decoder : (&mut HttpBodyCursor)] [code : i64]) : HttpBodyFramingByteResult
  (cond
    [(= code 10)
      (cond
        [(= decoder.remaining 0)
          (set! decoder.state (HttpBodyStateTrailers))
          (HttpBodyFramingByteOk)]
        [(> decoder.remaining (- (body-counter-max) decoder.decoded))
          (HttpBodyFramingByteErr
            (HttpBodyCounterOverflow)
            (HttpBodyPhaseChunkSizeLf))]
        [(body-total-exceeded? decoder decoder.remaining)
          (HttpBodyFramingByteErr
            (HttpBodyTotalExceeded)
            (HttpBodyPhaseChunkSizeLf))]
        [(>= decoder.data-chunks decoder.chunk-limits.max-data-chunks)
          (HttpBodyFramingByteErr
            (HttpBodyTooManyChunks)
            (HttpBodyPhaseChunkSizeLf))]
        [else
          (set! decoder.data-chunks (+ decoder.data-chunks 1))
          (set! decoder.state (HttpBodyStateChunkData))
          (HttpBodyFramingByteOk)])]
    [else
      (HttpBodyFramingByteErr
        (HttpBodyInvalidChunkTerminator)
        (HttpBodyPhaseChunkSizeLf))]))

;: Consume one byte of the size line or a data terminator.
(define (body-framing-byte! [decoder : (&mut HttpBodyCursor)] [byte : u8]) : HttpBodyFramingByteResult
  (let
    [code : i64 (cast byte : i64)]
    [phase : HttpBodyPhase (body-phase decoder (HttpBodyPhaseFeed))]
    (match decoder.state
      [(HttpBodyStateChunkDataCr)
        (if (= code 13)
          (begin
            (set! decoder.state (HttpBodyStateChunkDataLf))
            (HttpBodyFramingByteOk))
          (HttpBodyFramingByteErr (HttpBodyInvalidChunkTerminator) phase))]
      [(HttpBodyStateChunkDataLf)
        (if (= code 10)
          (begin
            (set! decoder.digits 0)
            (set! decoder.line-bytes 0)
            (set! decoder.extension-bytes 0)
            (set! decoder.state (HttpBodyStateChunkSize))
            (HttpBodyFramingByteOk))
          (HttpBodyFramingByteErr (HttpBodyInvalidChunkTerminator) phase))]
      [_
        (if (>= decoder.line-bytes decoder.chunk-limits.max-size-line-bytes)
          (HttpBodyFramingByteErr (HttpBodyChunkSizeLineExceeded) phase)
          (begin
            (set! decoder.line-bytes (+ decoder.line-bytes 1))
            (match decoder.state
              [(HttpBodyStateChunkSize) (body-size-byte! decoder code)]
              [(HttpBodyStateChunkExtension extension)
                (body-extension-byte!
                  decoder
                  (body-extension-next
                    (clone-http-body-extension-phase extension)
                    byte))]
              [_ (body-size-lf! decoder code)])))])))

;: The prepared parser owns its scratch. Its feed is given only bytes that
;: fit the remaining wire counter. Trailer offsets stay available verbatim,
;: while the outer error offset is relative to the body start.
(define (body-feed-trailers!
  [decoder : (&mut HttpBodyCursor)]
  [parser : http_trailer.HttpResponseTrailerParser]
  [input : (& bytes)]) : i64
  (let
    [start : i64
      (-
        decoder.wire-consumed
        (http_trailer.response-trailer-parser-consumed (& parser)))]
    (match (http_trailer.response-trailer-parser-feed parser input)
      [(HttpResponseTrailerFeedNeedInput next consumed)
        (set! decoder.wire-consumed (+ decoder.wire-consumed consumed))
        (set! decoder.trailers (HttpBodyTrailerParser next))
        consumed]
      [(HttpResponseTrailerFeedErr _ error consumed)
        (set! decoder.wire-consumed (+ decoder.wire-consumed consumed))
        (body-fail!
          decoder
          (HttpBodyTrailerFailure error)
          (HttpBodyPhaseTrailers)
          (+ start error.offset))
        consumed]
      [(HttpResponseTrailerFeedComplete next consumed)
        (set! decoder.wire-consumed (+ decoder.wire-consumed consumed))
        (match (http_trailer.response-trailer-parser-into-fields next)
          [(HttpResponseTrailerFieldsOk fields)
            (set! decoder.trailers (HttpBodyTrailerFields fields))
            (set! decoder.state (HttpBodyStateComplete (HttpBodyReuseEligible)))]
          [(HttpResponseTrailerFieldsErr error)
            (body-fail!
              decoder
              (HttpBodyTrailerFailure error)
              (HttpBodyPhaseTrailers)
              (+ start error.offset))
            unit])
        consumed])))

;: Expose a bounded input range and advance both checked counters.
(define (body-feed-data
  [cursor : HttpBodyCursor]
  [input : (& input bytes)]
  [offset : i64]) : (HttpBodyFeed input)
  (let
    [available : i64 (- (byte_buf.bytes-length input) offset)]
    [step : i64 (math.i64-min available cursor.limits.max-step-bytes)]
    [close-delimited : bool
      (match cursor.state
        [(HttpBodyStateCloseDelimited) true]
        [_ false])]
    [count : i64
      (if close-delimited
        step
        (math.i64-min step cursor.remaining))]
    [phase : HttpBodyPhase (body-phase (& cursor) (HttpBodyPhaseFeed))]
    (cond
      [(and close-delimited (body-total-exceeded? (& cursor) available))
        (let
          [failure : HttpBodyDecodeError
            (body-fail!
              (&mut cursor)
              (HttpBodyTotalExceeded)
              phase
              cursor.wire-consumed)]
          (HttpBodyFeed offset (HttpBodyError (HttpBodyDecoder cursor) failure)))]
      [(or
          (> count (- (body-counter-max) cursor.wire-consumed))
          (> count (- (body-counter-max) cursor.decoded)))
        (let
          [failure : HttpBodyDecodeError
            (body-fail!
              (&mut cursor)
              (HttpBodyCounterOverflow)
              phase
              cursor.wire-consumed)]
          (HttpBodyFeed offset (HttpBodyError (HttpBodyDecoder cursor) failure)))]
      [else
        (set! cursor.wire-consumed (+ cursor.wire-consumed count))
        (set! cursor.decoded (+ cursor.decoded count))
        (unless
          close-delimited
          (set! cursor.remaining (- cursor.remaining count))
          (when
            (= cursor.remaining 0)
            (set!
              cursor.state
              (match cursor.state
                [(HttpBodyStateFixed)
                  (HttpBodyStateComplete (HttpBodyReuseEligible))]
                [_ (HttpBodyStateChunkDataCr)]))))
        (HttpBodyFeed
          (+ offset count)
          (HttpBodyData
            (HttpBodyDataStep
              (byte_buf.bytes-slice-view input offset count)
              (HttpBodyDecoder cursor))))])))

;: Advance framing by one byte or delegate the available trailer section.
(define (body-feed-framing!
  [cursor : (&mut HttpBodyCursor)]
  [input : (& bytes)]
  [offset : i64]) : i64
  (let
    [wire-left : i64 (- (body-counter-max) cursor.wire-consumed)]
    (when
      (= wire-left 0)
      (let
        [phase : HttpBodyPhase (body-phase cursor (HttpBodyPhaseFeed))]
        (body-fail! cursor (HttpBodyCounterOverflow) phase cursor.wire-consumed)
        unit)
      (return 0))
    (match cursor.state
      [(HttpBodyStateTrailers)
        (let
          [saved : HttpBodyTrailerState
            (replace! cursor.trailers (HttpBodyNoTrailers))]
          (match saved
            [(HttpBodyTrailerParser parser)
              (let
                [available : i64 (- (byte_buf.bytes-length input) offset)]
                (body-feed-trailers!
                  cursor
                  parser
                  (byte_buf.bytes-slice-view
                    input
                    offset
                    (math.i64-min available wire-left))))]
            [_
              (body-fail!
                cursor
                (HttpBodyTrailerParserNotFresh)
                (HttpBodyPhaseTrailers)
                cursor.wire-consumed)
              0]))]
      [_
        (let
          [wire-offset : i64 cursor.wire-consumed]
          [result : HttpBodyFramingByteResult
            (body-framing-byte! cursor (byte_buf.bytes-ref input offset))]
          (set! cursor.wire-consumed (+ wire-offset 1))
          (match result
            [(HttpBodyFramingByteErr kind phase)
              (body-fail! cursor kind phase wire-offset)
              unit]
            [_ unit])
          1)])))

;: Consume an exact prefix and yield at most one borrowed view. An empty open
;: feed leaves the decoder unchanged. A finite close-delimited limit rejects
;: any input larger than the remaining allowance before exposing data.
(define (body-decoder-feed
  [decoder : HttpBodyDecoder]
  [input : (& input bytes)]) : (HttpBodyFeed input)
  (let
    [cursor : HttpBodyCursor decoder.cursor]
    [input-len : i64 (byte_buf.bytes-length input)]
    [consumed : i64 0]
    (while true
      (match cursor.state
        [(HttpBodyStateComplete _)
          (return
            (HttpBodyFeed consumed (HttpBodyComplete (HttpBodyDecoder cursor))))]
        [(HttpBodyStateFailed failure)
          (return
            (HttpBodyFeed
              consumed
              (HttpBodyError (HttpBodyDecoder cursor) failure)))]
        [_ unit])
      (when
        (= consumed input-len)
        (return
          (HttpBodyFeed consumed (HttpBodyNeedInput (HttpBodyDecoder cursor)))))
      (match cursor.state
        [(or (HttpBodyStateFixed) (HttpBodyStateCloseDelimited)
             (HttpBodyStateChunkData))
          (return (body-feed-data cursor input consumed))]
        [_
          (set!
            consumed
            (+ consumed (body-feed-framing! (&mut cursor) input consumed)))]))
    (HttpBodyFeed consumed (HttpBodyNeedInput (HttpBodyDecoder cursor)))))

;: Finish the open trailer section at orderly EOF. Keep the trailer-relative
;: diagnostic and report its body-relative position without consuming bytes.
(define (body-finish-trailers [decoder : HttpBodyDecoder]) : HttpBodyFinishResult
  (let
    [saved : HttpBodyTrailerState
      (replace! decoder.cursor.trailers (HttpBodyNoTrailers))]
    (match saved
      [(HttpBodyTrailerParser parser)
        (let
          [start : i64
            (-
              decoder.cursor.wire-consumed
              (http_trailer.response-trailer-parser-consumed (& parser)))]
          (match (http_trailer.response-trailer-parser-finish parser)
            [(HttpResponseTrailerFinishErr _ error)
              (let
                [failure : HttpBodyDecodeError
                  (body-fail!
                    (&mut decoder.cursor)
                    (HttpBodyTrailerFailure error)
                    (HttpBodyPhaseTrailers)
                    (+ start error.offset))]
                (return (HttpBodyFinishErr decoder failure)))]
            [_ unit]))]
      [_ unit])
    (let
      [failure : HttpBodyDecodeError
        (body-fail!
          (&mut decoder.cursor)
          (HttpBodyTrailerParserNotFresh)
          (HttpBodyPhaseTrailers)
          decoder.cursor.wire-consumed)]
      (HttpBodyFinishErr decoder failure))))

;: Deliver an explicit terminal transport event. Open fixed and chunked bodies
;: fail. Close-delimited bodies complete only on their transport's orderly
;: plain EOF or authenticated TLS close_notify, respectively.
(define (body-decoder-finish
  [decoder : HttpBodyDecoder]
  [signal : HttpBodyTerminalSignal]) : HttpBodyFinishResult
  (match decoder.cursor.state
    [(HttpBodyStateComplete _) (HttpBodyFinishComplete decoder)]
    [(HttpBodyStateFailed failure) (HttpBodyFinishErr decoder failure)]
    [_
      (let
        [clean-close : bool
          (match decoder.cursor.transport
            [(HttpBodyPlainTransport)
              (match signal
                [(HttpBodyOrderlyEof) true]
                [_ false])]
            [(HttpBodyTlsTransport)
              (match signal
                [(HttpBodyTlsCloseNotify) true]
                [_ false])])]
        [close-delimited : bool
          (match decoder.cursor.state
            [(HttpBodyStateCloseDelimited) true]
            [_ false])]
        (when
          clean-close
          (match decoder.cursor.state
            [(HttpBodyStateTrailers) (return (body-finish-trailers decoder))]
            [_ unit]))
        (if (and clean-close close-delimited)
          (begin
            (set!
              decoder.cursor.state
              (HttpBodyStateComplete (HttpBodyMustClose)))
            (HttpBodyFinishComplete decoder))
          (let
            [valid : bool
              (match decoder.cursor.transport
                [(HttpBodyPlainTransport)
                  (match signal
                    [(or (HttpBodyTlsCloseNotify) (HttpBodyTlsIncompleteClose)
                         (HttpBodyTlsAlert))
                      false]
                    [_ true])]
                [(HttpBodyTlsTransport)
                  (match signal
                    [(HttpBodyOrderlyEof) false]
                    [_ true])])]
            [phase : HttpBodyPhase
              (body-phase (& decoder.cursor) (HttpBodyPhaseTerminal))]
            [failure : HttpBodyDecodeError
              (body-fail!
                (&mut decoder.cursor)
                (if valid
                  (HttpBodyIncomplete signal)
                  (HttpBodyInvalidTerminalSignal signal))
                phase
                decoder.cursor.wire-consumed)]
            (HttpBodyFinishErr decoder failure))))]))

(cfg test (import stdlib.test))
(cfg test (import stdlib.profile))
(cfg test (import stdlib.net.http_trailer_policy))

(test
  http-body-counter-boundaries
  (let
    [source : String "abc"]
    [wire : (& source bytes) (byte_buf.str-as-bytes (& source))]
    [max : i64 (body-counter-max)]
    [choice : i64 0]
    (while (< choice 2)
      (match (body-decoder-new
        (HttpResponsePlanCloseDelimited)
        (HttpBodyPlainTransport)
        (default-body-decode-limits))
        [(HttpBodyDecoderNewOk decoder)
          (set!
            decoder.cursor.wire-consumed
            (if (= choice 0)
              (- max 2)
              0))
          (set!
            decoder.cursor.decoded
            (if (= choice 1)
              (- max 2)
              0))
          (let
            [fed : (HttpBodyFeed source) (body-decoder-feed decoder wire)]
            (test.assert-i64-eq fed.consumed 0 "overflow cannot expose a view")
            (match fed.step
              [(HttpBodyError _ failure)
                (test.assert-true
                  (match failure.kind
                    [(HttpBodyCounterOverflow) true]
                    [_ false])
                  "body counter overflow")]
              [_ (test.assert-true false "expected counter failure")]))]
        [_ (test.assert-true false "close init")])
      (set! choice (+ choice 1)))))

(test
  http-body-trailer-wire-boundary
  (match (http_trailer.response-trailer-parser-new
    (http_trailer.default-response-trailer-limits)
    (http_trailer_policy.trailer-policy-empty)
    (http_types.header-name-set-empty))
    [(HttpResponseTrailerParserNewOk parser)
      (match (body-decoder-new-chunked
        (HttpResponsePlanChunked)
        (HttpBodyPlainTransport)
        (default-body-decode-limits)
        (default-body-chunk-limits)
        parser)
        [(HttpBodyDecoderNewOk decoder)
          (let
            [source : String "0\r\n\r\nTAIL"]
            (set! decoder.cursor.wire-consumed (- (body-counter-max) 4))
            (let
              [fed : (HttpBodyFeed source)
                (body-decoder-feed decoder (byte_buf.str-as-bytes (& source)))]
              (test.assert-i64-eq
                fed.consumed
                4
                "trailer parser clipped to remaining wire allowance")
              (match fed.step
                [(HttpBodyError _ failure)
                  (test.assert-i64-eq
                    failure.wire-consumed
                    (body-counter-max)
                    "wire count at limit")
                  (test.assert-i64-eq
                    failure.offset
                    (body-counter-max)
                    "first unconsumed offset")
                  (test.assert-i64-eq
                    failure.decoded
                    0
                    "zero chunk emits nothing")
                  (test.assert-true
                    (match failure.kind
                      [(HttpBodyCounterOverflow) true]
                      [_ false])
                    "wire counter error")
                  (test.assert-true
                    (match failure.phase
                      [(HttpBodyPhaseTrailers) true]
                      [_ false])
                    "trailer phase")]
                [_ (test.assert-true false "expected trailer wire overflow")])))]
        [_ (test.assert-true false "chunk init")])]
    [_ (test.assert-true false "trailer init")]))

(test
  http-body-chunk-borrow-and-empty-allocations
  (match (http_trailer.response-trailer-parser-new
    (http_trailer.default-response-trailer-limits)
    (http_trailer_policy.trailer-policy-empty)
    (http_types.header-name-set-empty))
    [(HttpResponseTrailerParserNewOk parser)
      (match (body-decoder-new-chunked
        (HttpResponsePlanChunked)
        (HttpBodyPlainTransport)
        (default-body-decode-limits)
        (default-body-chunk-limits)
        parser)
        [(HttpBodyDecoderNewOk decoder)
          (let
            [source : String "7fFfFfFfFfFfFfFf;x=\"é\"\r\na"]
            [input : (& source bytes) (byte_buf.str-as-bytes (& source))]
            [before : i64 (profile.alloc-total)]
            [empty : (HttpBodyFeed source)
              (body-decoder-feed decoder (byte_buf.bytes-slice-view input 0 0))]
            (test.assert-i64-eq
              (- (profile.alloc-total) before)
              0
              "empty chunk feed is allocation-free")
            (test.assert-i64-eq
              empty.consumed
              0
              "empty chunk feed consumes nothing")
            (match empty.step
              [(HttpBodyNeedInput next)
                (let
                  [before : i64 (profile.alloc-total)]
                  [fed : (HttpBodyFeed source) (body-decoder-feed next input)]
                  (test.assert-i64-eq
                    (- (profile.alloc-total) before)
                    0
                    "size framing and data allocate nothing")
                  (test.assert-i64-eq
                    fed.consumed
                    (byte_buf.bytes-length input)
                    "maximum chunk prefix")
                  (match fed.step
                    [(HttpBodyData data)
                      (test.assert-i64-eq
                        (byte_buf.bytes-length (body-data-view (& data)))
                        1
                        "one data byte")
                      (let
                        [open : HttpBodyDecoder (body-data-resume data)]
                        (test.assert-i64-eq
                          open.cursor.remaining
                          (- (body-counter-max) 1)
                          "maximum chunk size"))]
                    [_ (test.assert-true false "expected borrowed chunk data")]))]
              [_ (test.assert-true false "expected NeedInput for empty feed")]))]
        [_ (test.assert-true false "chunk init")])]
    [_ (test.assert-true false "trailer init")]))

(test
  http-body-empty-base-feeds
  (let
    [source : String ""]
    [wire : (& source bytes) (byte_buf.str-as-bytes (& source))]
    [choice : i64 0]
    (while (< choice 4)
      (let
        [plan : http_types.HttpResponseBodyPlan
          (cond
            [(= choice 0) (HttpResponsePlanFixed 1)]
            [(= choice 1) (HttpResponsePlanCloseDelimited)]
            [(= choice 2) (HttpResponsePlanNone)]
            [else (HttpResponsePlanFixed 0)])]
        [before : i64 (profile.alloc-total)]
        (match (body-decoder-new
          plan
          (HttpBodyPlainTransport)
          (default-body-decode-limits))
          [(HttpBodyDecoderNewOk decoder)
            (let
              [fed : (HttpBodyFeed source) (body-decoder-feed decoder wire)]
              (test.assert-i64-eq
                (- (profile.alloc-total) before)
                0
                "empty base feed and init allocate nothing")
              (test.assert-i64-eq fed.consumed 0 "empty feed consumes nothing")
              (match fed.step
                [(HttpBodyNeedInput next)
                  (test.assert-true (< choice 2) "open base outcome")
                  (test.assert-i64-eq
                    (body-decoder-wire-consumed (& next))
                    0
                    "wire count unchanged")
                  (test.assert-i64-eq
                    (body-decoder-decoded (& next))
                    0
                    "decoded count unchanged")]
                [(HttpBodyComplete _)
                  (test.assert-true (>= choice 2) "terminal base outcome")]
                [_ (test.assert-true false "unexpected empty outcome")]))]
          [_ (test.assert-true false "base init")]))
      (set! choice (+ choice 1)))))