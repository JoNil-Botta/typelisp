;# Bounded incremental HTTP/1.1 request-body encoding.
;#
;# Pass the checked request head's body plan to request-body-encoder-new with
;# limits for the stream. default-request-body-limits supplies a starting point.
;# Pass borrowed producer bytes to request-body-push
;# and advance the producer by exactly the returned frame's consumed count.
;# If a frame consumes a prefix, present the unconsumed suffix again. An input
;# slice must fit max-input-bytes even if a frame can carry only a prefix.
;#
;# Each returned frame is owned in the active arena. Encode in a scope that
;# can reclaim frames after use. The encoder retains no input or output bytes.
;# Counters track bytes encoded, independently of any transport writes.
;#
;# Call request-body-finish once with ordered trailers and the shared trailer
;# policy. Use empty headers and an empty policy when sending no trailers.
;# An empty push makes no progress in an open mode. A fixed stream at zero
;# remaining bytes is awaiting finish and rejects further pushes.
;# After failure, both operations return the original failure and no frame.
(import stdlib.byte_buf)
(import stdlib.net.http_head_codec)
(import stdlib.net.http_trailer_policy as trailer_policy)
(import stdlib.net.http_types)

;: All limits are nonnegative. Chunk count includes the terminal chunk.
;: Overhead counts all output other than payload. Trailer line bytes exclude
;: CRLF, field bytes count name plus value per field, and trailer total bytes
;: count all field lines including their CRLFs.
(defstruct HttpRequestBodyLimits
  (max-input-bytes i64)
  (max-frame-bytes i64)
  (max-chunks i64)
  (max-overhead-bytes i64)
  (max-trailer-line-bytes i64)
  (max-trailer-fields i64)
  (max-trailer-field-bytes i64)
  (max-trailer-total-bytes i64))

;: Framing mode and the remaining length of a fixed stream.
(defenum HttpRequestBodyMode
  (HttpRequestBodyNoBody)
  (HttpRequestBodyFixedRemaining i64)
  (HttpRequestBodyChunkedOpen))

;: Operation that first caused a terminal failure.
(defenum HttpRequestBodyPhase
  (HttpRequestBodyInit)
  (HttpRequestBodyPush)
  (HttpRequestBodyFinish))

;: Cumulative counts for successfully produced frames.
(defstruct HttpRequestBodyProgress
  (payload-bytes i64)
  (wire-bytes i64)
  (overhead-bytes i64)
  (chunks i64))

;: Stable input, state, resource, and trailer failures.
(defenum HttpRequestBodyErrorKind
  (HttpRequestBodyInvalidLimits)
  (HttpRequestBodyInvalidPlan)
  (HttpRequestBodyAlreadyComplete)
  (HttpRequestBodyUnexpectedInput)
  (HttpRequestBodyFixedInputExceedsRemaining)
  (HttpRequestBodyFixedAwaitingFinish)
  (HttpRequestBodyFixedIncomplete)
  (HttpRequestBodyUnexpectedTrailers)
  (HttpRequestBodyInputLimit)
  (HttpRequestBodyFrameLimit)
  (HttpRequestBodyChunkLimit)
  (HttpRequestBodyOverheadLimit)
  (HttpRequestBodyCounterOverflow)
  (HttpRequestBodyInvalidTrailers)
  (HttpRequestBodyTrailerLineLimit)
  (HttpRequestBodyTrailerCountLimit)
  (HttpRequestBodyTrailerFieldLimit)
  (HttpRequestBodyTrailerTotalLimit)
  (HttpRequestBodyTrailerRejected trailer_policy.HttpTrailerError))

;: Snapshot of the failing operation and all successfully encoded progress.
(defstruct HttpRequestBodyError
  (kind HttpRequestBodyErrorKind)
  (mode HttpRequestBodyMode)
  (phase HttpRequestBodyPhase)
  (progress HttpRequestBodyProgress))

;: Lifecycle of a request encoder. Failed preserves the first error.
(defenum HttpRequestBodyState
  (HttpRequestBodyOpen)
  (HttpRequestBodyComplete)
  (HttpRequestBodyFailed HttpRequestBodyError))

;: Inspect mode, state, and progress on this owner. Only the encoder operations
;: may update its bookkeeping.
(defstruct HttpRequestBodyEncoder
  (mode HttpRequestBodyMode)
  (state HttpRequestBodyState)
  (progress HttpRequestBodyProgress)
  (limits HttpRequestBodyLimits)
  (declared http_types.HttpHeaderNameSet))

;: Checked encoder construction or an initialization failure.
(defenum HttpRequestBodyNewResult
  (:must-use)
  (HttpRequestBodyNewOk HttpRequestBodyEncoder)
  (HttpRequestBodyNewErr HttpRequestBodyError))

;: NoFrame consumes zero bytes. Frame carries its consumed count and wire
;: bytes. A terminal frame consumes zero producer bytes.
(defenum HttpRequestBodyStep
  (:must-use)
  (HttpRequestBodyNoFrame)
  (HttpRequestBodyFrame i64 byte_buf.ByteBuf)
  (HttpRequestBodyErr HttpRequestBodyError))

;: Result of preflighting all cumulative counters for a frame.
(defenum HttpRequestBodyProgressResult
  (:must-use)
  (HttpRequestBodyProgressOk HttpRequestBodyProgress)
  (HttpRequestBodyProgressErr HttpRequestBodyErrorKind))

;: Preflighted wire size of the terminal frame or a limit error.
(defenum HttpRequestBodyTerminalSizeResult
  (:must-use)
  (HttpRequestBodyTerminalSizeOk i64)
  (HttpRequestBodyTerminalSizeErr HttpRequestBodyErrorKind))

;: Default bounds for producer chunks, wire frames, and trailers.
(define (default-request-body-limits) : HttpRequestBodyLimits
  (HttpRequestBodyLimits 65536 65536 1048576 16777216 8192 100 8192 65536))

;: True when all request-body bounds are nonnegative.
(define (request-body-limits-valid? [limits : (& HttpRequestBodyLimits)]) : bool
  (and
    (>= limits.max-input-bytes 0)
    (>= limits.max-frame-bytes 0)
    (>= limits.max-chunks 0)
    (>= limits.max-overhead-bytes 0)
    (>= limits.max-trailer-line-bytes 0)
    (>= limits.max-trailer-fields 0)
    (>= limits.max-trailer-field-bytes 0)
    (>= limits.max-trailer-total-bytes 0)))

;: Begin encoding the checked plan returned by the request head serializer.
(define (request-body-encoder-new
  [plan : http_types.HttpRequestBodyPlan]
  [limits : HttpRequestBodyLimits]) : HttpRequestBodyNewResult
  (let
    [mode : HttpRequestBodyMode
      (match (& plan)
        [(HttpRequestPlanNone) (HttpRequestBodyNoBody)]
        [(HttpRequestPlanFixed length) (HttpRequestBodyFixedRemaining length)]
        [(HttpRequestPlanChunked _ _) (HttpRequestBodyChunkedOpen)])]
    [progress : HttpRequestBodyProgress (HttpRequestBodyProgress 0 0 0 0)]
    (unless
      (request-body-limits-valid? (& limits))
      (return
        (HttpRequestBodyNewErr
          (HttpRequestBodyError
            (HttpRequestBodyInvalidLimits)
            mode
            (HttpRequestBodyInit)
            progress))))
    (let
      [declared : http_types.HttpHeaderNameSet
        (match plan
          [(HttpRequestPlanNone) (http_types.header-name-set-empty)]
          [(HttpRequestPlanFixed length)
            (when
              (< length 0)
              (return
                (HttpRequestBodyNewErr
                  (HttpRequestBodyError
                    (HttpRequestBodyInvalidPlan)
                    mode
                    (HttpRequestBodyInit)
                    progress))))
            (http_types.header-name-set-empty)]
          [(HttpRequestPlanChunked _ declared)
            (unless
              (http_types.header-name-set-valid? (& declared))
              (return
                (HttpRequestBodyNewErr
                  (HttpRequestBodyError
                    (HttpRequestBodyInvalidPlan)
                    mode
                    (HttpRequestBodyInit)
                    progress))))
            declared])]
      (HttpRequestBodyNewOk
        (HttpRequestBodyEncoder
          mode
          (HttpRequestBodyOpen)
          progress
          limits
          declared)))))

;: Record the first failure without changing any progress counter.
(define (request-body-fail!
  [encoder : (&mut HttpRequestBodyEncoder)]
  [phase : HttpRequestBodyPhase]
  [kind : HttpRequestBodyErrorKind]) : HttpRequestBodyStep
  (let
    [mode : HttpRequestBodyMode
      (match (& encoder.mode)
        [(HttpRequestBodyNoBody) (HttpRequestBodyNoBody)]
        [(HttpRequestBodyFixedRemaining remaining)
          (HttpRequestBodyFixedRemaining remaining)]
        [(HttpRequestBodyChunkedOpen) (HttpRequestBodyChunkedOpen)])]
    [error : HttpRequestBodyError
      (HttpRequestBodyError
        kind
        mode
        phase
        (HttpRequestBodyProgress
          encoder.progress.payload-bytes
          encoder.progress.wire-bytes
          encoder.progress.overhead-bytes
          encoder.progress.chunks))]
    (set! encoder.state (HttpRequestBodyFailed error))
    (HttpRequestBodyErr error)))

;: Check every cumulative addition before allocating or updating progress.
(define (request-body-next-progress
  [encoder : (& HttpRequestBodyEncoder)]
  [payload : i64]
  [wire : i64]
  [overhead : i64]
  [chunks : i64]) : HttpRequestBodyProgressResult
  (let
    [max-counter : i64 9223372036854775807]
    [next-payload : i64
      (http_types.bounded-field-length-add
        encoder.progress.payload-bytes
        payload
        max-counter)]
    [next-wire : i64
      (http_types.bounded-field-length-add
        encoder.progress.wire-bytes
        wire
        max-counter)]
    [next-overhead : i64
      (http_types.bounded-field-length-add
        encoder.progress.overhead-bytes
        overhead
        max-counter)]
    [next-chunks : i64
      (http_types.bounded-field-length-add
        encoder.progress.chunks
        chunks
        max-counter)]
    (cond
      [(or
          (< next-payload 0)
          (< next-wire 0)
          (< next-overhead 0)
          (< next-chunks 0))
        (HttpRequestBodyProgressErr (HttpRequestBodyCounterOverflow))]
      [(> next-chunks encoder.limits.max-chunks)
        (HttpRequestBodyProgressErr (HttpRequestBodyChunkLimit))]
      [(> next-overhead encoder.limits.max-overhead-bytes)
        (HttpRequestBodyProgressErr (HttpRequestBodyOverheadLimit))]
      [else
        (HttpRequestBodyProgressOk
          (HttpRequestBodyProgress
            next-payload
            next-wire
            next-overhead
            next-chunks))])))

;: Number of hexadecimal digits needed for a nonnegative size.
(define (request-body-hex-width [value : i64]) : i64
  (let
    [digits : i64 1]
    (while (>= value 16)
      (set! value (shr value 4))
      (set! digits (+ digits 1)))
    digits))

;: Copy a bounded prefix of an already checked fixed-length input.
(define (request-body-emit-fixed!
  [encoder : (&mut HttpRequestBodyEncoder)]
  [input : (& bytes)]
  [length : i64]
  [remaining : i64]) : HttpRequestBodyStep
  (let
    [cap : i64 encoder.limits.max-frame-bytes]
    [count : i64
      (if (< length cap)
        length
        cap)]
    (when
      (= count 0)
      (return
        (request-body-fail!
          encoder
          (HttpRequestBodyPush)
          (HttpRequestBodyFrameLimit))))
    (match (request-body-next-progress encoder count count 0 0)
      [(HttpRequestBodyProgressErr kind)
        (request-body-fail! encoder (HttpRequestBodyPush) kind)]
      [(HttpRequestBodyProgressOk progress)
        (let
          [frame : byte_buf.ByteBuf (byte_buf.from-bytes-range input 0 count)]
          (set! encoder.progress progress)
          (set!
            encoder.mode
            (HttpRequestBodyFixedRemaining (- remaining count)))
          (HttpRequestBodyFrame count frame))])))

;: Frame the largest fitting prefix of a checked nonempty input.
(define (request-body-emit-chunk!
  [encoder : (&mut HttpRequestBodyEncoder)]
  [input : (& bytes)]
  [length : i64]) : HttpRequestBodyStep
  (let
    [cap : i64 encoder.limits.max-frame-bytes]
    (when
      (< cap 6)
      (return
        (request-body-fail!
          encoder
          (HttpRequestBodyPush)
          (HttpRequestBodyFrameLimit))))
    (let
      [payload-cap : i64 (- cap 5)]
      [count : i64
        (if (< length payload-cap)
          length
          payload-cap)]
      [digits : i64 (request-body-hex-width count)]
      ;; At least one digit is required, and i64 needs at most 16. Starting
      ;; at cap minus five means at most 15 decrements, even at a width boundary.
      (while (> (+ digits 4) (- cap count))
        (set! count (- count 1))
        (set! digits (request-body-hex-width count)))
      (let
        [overhead : i64 (+ digits 4)]
        [size : i64 (+ count overhead)]
        (match (request-body-next-progress encoder count size overhead 1)
          [(HttpRequestBodyProgressErr kind)
            (request-body-fail! encoder (HttpRequestBodyPush) kind)]
          [(HttpRequestBodyProgressOk progress)
            (let
              [out : byte_buf.ByteBuf (byte_buf.with-capacity size)]
              [digit : i64 digits]
              ;; Each append fits the preflighted capacity exactly in aggregate.
              (while (> digit 0)
                (set! digit (- digit 1))
                (let
                  [nibble : i64 (bit-and (shr count (* digit 4)) 15)]
                  (set!
                    out
                    (byte_buf.push
                      out
                      (cast
                        (+
                          nibble
                          (if (< nibble 10)
                            48
                            87))
                        : u8)))))
              (set! out (byte_buf.append-string out "\r\n"))
              (set! out (byte_buf.append-bytes-range out input 0 count))
              (set! out (byte_buf.append-string out "\r\n"))
              (set! encoder.progress progress)
              (HttpRequestBodyFrame count out))])))))

;: Produce at most one frame from the borrowed input.
(define (request-body-push
  [encoder : (&mut HttpRequestBodyEncoder)]
  [input : (& bytes)]) : HttpRequestBodyStep
  (match (& encoder.state)
    [(HttpRequestBodyFailed error) (HttpRequestBodyErr error)]
    [(HttpRequestBodyComplete)
      (request-body-fail!
        encoder
        (HttpRequestBodyPush)
        (HttpRequestBodyAlreadyComplete))]
    [(HttpRequestBodyOpen)
      (let
        [length : i64 (byte_buf.bytes-length input)]
        (when
          (> length encoder.limits.max-input-bytes)
          (return
            (request-body-fail!
              encoder
              (HttpRequestBodyPush)
              (HttpRequestBodyInputLimit))))
        (match (& encoder.mode)
          [(HttpRequestBodyNoBody)
            (if (= length 0)
              (HttpRequestBodyNoFrame)
              (request-body-fail!
                encoder
                (HttpRequestBodyPush)
                (HttpRequestBodyUnexpectedInput)))]
          [(HttpRequestBodyFixedRemaining remaining)
            (cond
              [(= remaining 0)
                (request-body-fail!
                  encoder
                  (HttpRequestBodyPush)
                  (HttpRequestBodyFixedAwaitingFinish))]
              [(> length remaining)
                (request-body-fail!
                  encoder
                  (HttpRequestBodyPush)
                  (HttpRequestBodyFixedInputExceedsRemaining))]
              [(= length 0) (HttpRequestBodyNoFrame)]
              [else (request-body-emit-fixed! encoder input length remaining)])]
          [(HttpRequestBodyChunkedOpen)
            (if (= length 0)
              (HttpRequestBodyNoFrame)
              (request-body-emit-chunk! encoder input length))]))]))

;: Measure the complete terminal frame before inspecting field contents or
;: allocating output. The outer bounds also limit the shared validator's work.
(define (request-body-terminal-size
  [trailers : (& trailers http_types.HttpHeaders)]
  [limits : (& HttpRequestBodyLimits)]) : HttpRequestBodyTerminalSizeResult
  (cond
    [(or (< trailers.len 0) (> trailers.len (array-length trailers.slots)))
      (HttpRequestBodyTerminalSizeErr (HttpRequestBodyInvalidTrailers))]
    [(> trailers.len limits.max-trailer-fields)
      (HttpRequestBodyTerminalSizeErr (HttpRequestBodyTrailerCountLimit))]
    [(< limits.max-frame-bytes 5)
      (HttpRequestBodyTerminalSizeErr (HttpRequestBodyFrameLimit))]
    [else
      (let
        [total : i64 0]
        [index : i64 0]
        (while (< index trailers.len)
          (let
            [field : (& trailers http_types.HttpHeaderField)
              (http_types.headers-ref trailers index)]
            [name : i64 field.name.bytes.len]
            [value : i64 field.value.bytes.len]
            (when
              (or
                (< name 0)
                (> name (array-length field.name.bytes.slots))
                (< value 0)
                (> value (array-length field.value.bytes.slots)))
              (return
                (HttpRequestBodyTerminalSizeErr
                  (HttpRequestBodyInvalidTrailers))))
            (let
              [field-size : i64
                (http_types.bounded-field-length-add
                  name
                  value
                  limits.max-trailer-field-bytes)]
              [line-size : i64
                (http_types.bounded-field-length-add
                  field-size
                  2
                  limits.max-trailer-line-bytes)]
              [wire-size : i64
                (http_types.bounded-field-length-add
                  line-size
                  2
                  limits.max-trailer-total-bytes)]
              (cond
                [(< field-size 0)
                  (return
                    (HttpRequestBodyTerminalSizeErr
                      (HttpRequestBodyTrailerFieldLimit)))]
                [(< line-size 0)
                  (return
                    (HttpRequestBodyTerminalSizeErr
                      (HttpRequestBodyTrailerLineLimit)))]
                [else
                  (set!
                    total
                    (http_types.bounded-field-length-add
                      total
                      wire-size
                      limits.max-trailer-total-bytes))
                  (when
                    (< total 0)
                    (return
                      (HttpRequestBodyTerminalSizeErr
                        (HttpRequestBodyTrailerTotalLimit))))]))
            (set! index (+ index 1))))
        (let
          [size : i64
            (http_types.bounded-field-length-add total 5 limits.max-frame-bytes)]
          (if (< size 0)
            (HttpRequestBodyTerminalSizeErr (HttpRequestBodyFrameLimit))
            (HttpRequestBodyTerminalSizeOk size))))]))

;: Preflight the terminal frame, then emit the ordered trailers.
(define (request-body-finish-chunked!
  [encoder : (&mut HttpRequestBodyEncoder)]
  [trailers : (& http_types.HttpHeaders)]
  [policy : (& trailer_policy.HttpTrailerPolicy)]) : HttpRequestBodyStep
  (let
    [size : i64
      (match (request-body-terminal-size trailers (& encoder.limits))
        [(HttpRequestBodyTerminalSizeOk size) size]
        [(HttpRequestBodyTerminalSizeErr kind)
          (return (request-body-fail! encoder (HttpRequestBodyFinish) kind))])]
    [progress : HttpRequestBodyProgress
      (match (request-body-next-progress encoder 0 size size 1)
        [(HttpRequestBodyProgressOk progress) progress]
        [(HttpRequestBodyProgressErr kind)
          (return (request-body-fail! encoder (HttpRequestBodyFinish) kind))])]
    ;; Numeric preflight has already enforced the precise independent limits.
    ;; Size is positive and bounds every field and the section for this call.
    (let
      [limits : http_types.HttpHeadLimits
        (http_types.HttpHeadLimits
          size
          size
          (if (= trailers.len 0)
            1
            trailers.len)
          size
          size)]
      (match (trailer_policy.validate-request-trailer-fields
        policy
        trailers
        (& encoder.declared)
        (& limits))
        [(HttpTrailerValidationOk) unit]
        [(HttpTrailerValidationErr error)
          (return
            (request-body-fail!
              encoder
              (HttpRequestBodyFinish)
              (HttpRequestBodyTrailerRejected error)))]))
    (let
      [out : byte_buf.ByteBuf
        (byte_buf.append-string (byte_buf.with-capacity size) "0\r\n")]
      [index : i64 0]
      (while (< index trailers.len)
        (set!
          out
          (http_head_codec.append-request-field
            out
            (http_types.headers-ref trailers index)))
        (set! index (+ index 1)))
      (set! out (byte_buf.append-string out "\r\n"))
      (set! encoder.progress progress)
      (set! encoder.state (HttpRequestBodyComplete))
      (HttpRequestBodyFrame 0 out))))

;: Finish exactly once. Chunked finish emits one complete terminal frame.
(define (request-body-finish
  [encoder : (&mut HttpRequestBodyEncoder)]
  [trailers : (& http_types.HttpHeaders)]
  [policy : (& trailer_policy.HttpTrailerPolicy)]) : HttpRequestBodyStep
  (match (& encoder.state)
    [(HttpRequestBodyFailed error) (HttpRequestBodyErr error)]
    [(HttpRequestBodyComplete)
      (request-body-fail!
        encoder
        (HttpRequestBodyFinish)
        (HttpRequestBodyAlreadyComplete))]
    [(HttpRequestBodyOpen)
      (match (& encoder.mode)
        [(HttpRequestBodyChunkedOpen)
          (return (request-body-finish-chunked! encoder trailers policy))]
        [(HttpRequestBodyFixedRemaining remaining)
          (when
            (!= remaining 0)
            (return
              (request-body-fail!
                encoder
                (HttpRequestBodyFinish)
                (HttpRequestBodyFixedIncomplete))))]
        [(HttpRequestBodyNoBody) unit])
      (when
        (!= trailers.len 0)
        (return
          (request-body-fail!
            encoder
            (HttpRequestBodyFinish)
            (HttpRequestBodyUnexpectedTrailers))))
      (set! encoder.state (HttpRequestBodyComplete))
      (HttpRequestBodyNoFrame)]))