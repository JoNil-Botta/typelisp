(import stdlib.io)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.net.http_body_encode as body)
(import stdlib.net.http_head_codec as head)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)
(import stdlib.test as assert)

(define (start
  [plan : http.HttpRequestBodyPlan]
  [limits : body.HttpRequestBodyLimits]) : body.HttpRequestBodyEncoder
  (match (body.request-body-encoder-new plan limits)
    [(HttpRequestBodyNewOk encoder) encoder]
    [(HttpRequestBodyNewErr _) (io.panic "expected a valid request encoder")]))

(define (start-chunked [limits : body.HttpRequestBodyLimits]) : body.HttpRequestBodyEncoder
  (start
    (HttpRequestPlanChunked
      (Http11ChunkedAuthorized)
      (http.header-name-set-empty))
    limits))

(define (push [encoder : (&mut body.HttpRequestBodyEncoder)] [text : String]) : body.HttpRequestBodyStep
  (body.request-body-push encoder (byte_buf.str-as-bytes (& text))))

(define (finish-empty [encoder : (&mut body.HttpRequestBodyEncoder)]) : body.HttpRequestBodyStep
  (body.request-body-finish
    encoder
    (& (http.headers-empty))
    (& (policy.trailer-policy-empty))))

(define (expect-no-frame [step : body.HttpRequestBodyStep]) : unit
  (match step
    [(HttpRequestBodyNoFrame) unit]
    [_ (io.panic "expected no frame")]))

(define (expect-frame
  [step : body.HttpRequestBodyStep]
  [consumed : i64]
  [wire : String]) : unit
  (match step
    [(HttpRequestBodyFrame count buf)
      (assert.assert-i64-eq count consumed "frame consumed count")
      (assert.assert-i64-eq
        (byte_buf.capacity buf)
        (string-length wire)
        "exact frame allocation")
      (assert.assert-string-eq
        (& (byte_buf.to-string buf))
        (& wire)
        "wire bytes")]
    [_ (io.panic "expected a frame")]))

(define (progress-eq?
  [actual : (& body.HttpRequestBodyProgress)]
  [expected : (& body.HttpRequestBodyProgress)]) : bool
  (and
    (= actual.payload-bytes expected.payload-bytes)
    (= actual.wire-bytes expected.wire-bytes)
    (= actual.overhead-bytes expected.overhead-bytes)
    (= actual.chunks expected.chunks)))

(define (trailer-kind-tag [kind : (& policy.HttpTrailerErrorKind)]) : i64
  (match kind
    [(HttpTrailerUndeclaredName) 1]
    [(HttpTrailerUnapprovedName) 2]
    [(HttpTrailerForbiddenName) 3]
    [(HttpTrailerDuplicateField) 4]
    [(HttpTrailerSensitivityMismatch) 5]
    [(HttpTrailerInvalidField (HttpInvalidControlByte)) 6]
    [(HttpTrailerCorruptPolicy) 7]
    [_ 0]))

(define (kind-tag [kind : (& body.HttpRequestBodyErrorKind)]) : i64
  (match kind
    [(HttpRequestBodyInvalidLimits) 1]
    [(HttpRequestBodyInvalidPlan) 2]
    [(HttpRequestBodyAlreadyComplete) 3]
    [(HttpRequestBodyUnexpectedInput) 4]
    [(HttpRequestBodyFixedInputExceedsRemaining) 5]
    [(HttpRequestBodyFixedAwaitingFinish) 6]
    [(HttpRequestBodyFixedIncomplete) 7]
    [(HttpRequestBodyUnexpectedTrailers) 8]
    [(HttpRequestBodyInputLimit) 9]
    [(HttpRequestBodyFrameLimit) 10]
    [(HttpRequestBodyChunkLimit) 11]
    [(HttpRequestBodyOverheadLimit) 12]
    [(HttpRequestBodyCounterOverflow) 13]
    [(HttpRequestBodyInvalidTrailers) 14]
    [(HttpRequestBodyTrailerLineLimit) 15]
    [(HttpRequestBodyTrailerCountLimit) 16]
    [(HttpRequestBodyTrailerFieldLimit) 17]
    [(HttpRequestBodyTrailerTotalLimit) 18]
    [(HttpRequestBodyTrailerRejected _) 19]))

(define (expect-kind
  [actual : (& body.HttpRequestBodyErrorKind)]
  [expected : (& body.HttpRequestBodyErrorKind)]) : unit
  (assert.assert-i64-eq (kind-tag actual) (kind-tag expected) "error kind")
  (match expected
    [(HttpRequestBodyTrailerRejected want)
      (match actual
        [(HttpRequestBodyTrailerRejected got)
          (assert.assert-i64-eq
            (trailer-kind-tag (& got.kind))
            (trailer-kind-tag (& want.kind))
            "trailer error kind")
          (assert.assert-i64-eq got.index want.index "trailer error index")
          (assert.assert-i64-eq got.offset want.offset "trailer error offset")]
        [_ (io.panic "expected trailer policy error")])]
    [_ unit]))

(define (expect-error
  [step : body.HttpRequestBodyStep]
  [kind : body.HttpRequestBodyErrorKind]
  [phase : body.HttpRequestBodyPhase]
  [progress : body.HttpRequestBodyProgress]) : unit
  (match step
    [(HttpRequestBodyErr error)
      (expect-kind (& error.kind) (& kind))
      (assert.assert-true (= error.phase phase) "error phase")
      (assert.assert-true
        (progress-eq? (& error.progress) (& progress))
        "failure progress")]
    [_ (io.panic "expected terminal failure")]))

(define (field
  [name : String]
  [value : String]
  [sensitivity : http.HttpHeaderSensitivity]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderValue (byte_buf.from-string value))
    sensitivity))

(define (one-field [name : String] [value : String]) : http.HttpHeaders
  (http.headers-append
    (http.headers-empty)
    (field name value (HttpHeaderPublic))))

(define (allow
  [rules : policy.HttpTrailerPolicy]
  [name : String]
  [sensitivity : http.HttpHeaderSensitivity]
  [multiplicity : policy.HttpTrailerMultiplicity]) : policy.HttpTrailerPolicy
  (match (policy.trailer-policy-add
    rules
    (http.HttpHeaderName (byte_buf.from-string name))
    sensitivity
    multiplicity)
    [(HttpTrailerPolicyAddOk result) result]
    [_ (io.panic "expected trailer policy entry")]))

(define (declare [names : http.HttpHeaderNameSet] [name : String]) : http.HttpHeaderNameSet
  (http.header-name-set-add names (byte_buf.str-as-bytes (& name))))

(test
  http-request-body-none-and-zero
  (let
    [limits : body.HttpRequestBodyLimits
      (body.HttpRequestBodyLimits 0 0 0 0 0 0 0 0)]
    [none : body.HttpRequestBodyEncoder (start (HttpRequestPlanNone) limits)]
    [zero : body.HttpRequestBodyEncoder (start (HttpRequestPlanFixed 0) limits)]
    [trailers : http.HttpHeaders (http.headers-empty)]
    [rules : policy.HttpTrailerPolicy (policy.trailer-policy-empty)]
    [before : arena.ArenaMark (arena.mark)]
    (expect-no-frame (push (&mut none) ""))
    (expect-no-frame
      (body.request-body-finish (&mut none) (& trailers) (& rules)))
    (expect-no-frame
      (body.request-body-finish (&mut zero) (& trailers) (& rules)))
    (assert.assert-true
      (arena.mark-eq? before (arena.mark))
      "empty steps allocate nothing")
    (assert.assert-true
      (match (& none.state)
        [(HttpRequestBodyComplete) true]
        [_ false])
      "no-body completed")
    (assert.assert-true
      (match (& zero.state)
        [(HttpRequestBodyComplete) true]
        [_ false])
      "zero fixed completed")
    (expect-error
      (push (&mut none) "")
      (HttpRequestBodyAlreadyComplete)
      (HttpRequestBodyPush)
      (body.HttpRequestBodyProgress 0 0 0 0))
    (expect-error
      (finish-empty (&mut zero))
      (HttpRequestBodyAlreadyComplete)
      (HttpRequestBodyFinish)
      (body.HttpRequestBodyProgress 0 0 0 0))))

(test
  http-request-body-fixed-prefixes
  (let
    [limits : body.HttpRequestBodyLimits
      (body.HttpRequestBodyLimits 5 2 0 0 0 0 0 0)]
    [encoder : body.HttpRequestBodyEncoder
      (start (HttpRequestPlanFixed 5) limits)]
    [before : arena.ArenaMark (arena.mark)]
    (expect-no-frame (push (&mut encoder) ""))
    (assert.assert-true
      (arena.mark-eq? before (arena.mark))
      "empty fixed push allocates nothing")
    (expect-frame (push (&mut encoder) "abcde") 2 "ab")
    (assert.assert-true
      (= encoder.mode (body.HttpRequestBodyFixedRemaining 3))
      "fixed remaining")
    (expect-frame (push (&mut encoder) "cde") 2 "cd")
    (expect-frame (push (&mut encoder) "e") 1 "e")
    (assert.assert-true
      (match (& encoder.state)
        [(HttpRequestBodyOpen) true]
        [_ false])
      "still requires finish")
    (expect-no-frame (finish-empty (&mut encoder)))
    (assert.assert-true
      (progress-eq?
        (& encoder.progress)
        (& (body.HttpRequestBodyProgress 5 5 0 0)))
      "fixed totals"))
  (let
    [encoder : body.HttpRequestBodyEncoder
      (start
        (HttpRequestPlanFixed 9223372036854775807)
        (body.HttpRequestBodyLimits 8 1 0 0 0 0 0 0))]
    [input : byte_buf.ByteBuf (byte_buf.from-string "xy")]
    (match (body.request-body-push (&mut encoder) (byte_buf.as-bytes (& input)))
      [(HttpRequestBodyFrame count wire)
        (set! input (byte_buf.set! input 0 (cast 0 : u8)))
        (assert.assert-i64-eq count 1 "large plan consumed count")
        (assert.assert-i64-eq
          (byte_buf.capacity wire)
          1
          "large plan allocates one byte")
        (assert.assert-i64-eq
          (cast (byte_buf.ref wire 0) : i64)
          120
          "frame owns a copy")]
      [_ (io.panic "large plan prefix failed")])
    (match (body.request-body-push (&mut encoder) (byte_buf.as-bytes (& input)))
      [(HttpRequestBodyFrame _ wire)
        (assert.assert-i64-eq
          (cast (byte_buf.ref wire 0) : i64)
          0
          "binary NUL preserved")]
      [_ (io.panic "NUL prefix failed")])))

(test
  http-request-body-fixed-failures
  (let
    [limits : body.HttpRequestBodyLimits
      (body.HttpRequestBodyLimits 5 1 0 0 0 0 0 0)]
    [none : body.HttpRequestBodyEncoder (start (HttpRequestPlanNone) limits)]
    [fixed : body.HttpRequestBodyEncoder
      (start (HttpRequestPlanFixed 2) limits)]
    [early : body.HttpRequestBodyEncoder
      (start (HttpRequestPlanFixed 1) limits)]
    [exact : body.HttpRequestBodyEncoder
      (start (HttpRequestPlanFixed 1) limits)]
    [zero : body.HttpRequestBodyProgress (body.HttpRequestBodyProgress 0 0 0 0)]
    [one : body.HttpRequestBodyProgress (body.HttpRequestBodyProgress 1 1 0 0)]
    (expect-error
      (push (&mut none) "x")
      (HttpRequestBodyUnexpectedInput)
      (HttpRequestBodyPush)
      zero)
    (expect-error
      (finish-empty (&mut early))
      (HttpRequestBodyFixedIncomplete)
      (HttpRequestBodyFinish)
      zero)
    (expect-frame (push (&mut fixed) "a") 1 "a")
    (let
      [before : arena.ArenaMark (arena.mark)]
      (match (push (&mut fixed) "bc")
        [(HttpRequestBodyErr error)
          (assert.assert-true
            (= error.mode (body.HttpRequestBodyFixedRemaining 1))
            "failed fixed mode")
          (expect-error
            (body.HttpRequestBodyErr error)
            (HttpRequestBodyFixedInputExceedsRemaining)
            (HttpRequestBodyPush)
            one)]
        [_ (io.panic "excess input emitted a prefix")])
      (assert.assert-true
        (arena.mark-eq? before (arena.mark))
        "fixed excess rejected before allocation"))
    (expect-error
      (finish-empty (&mut fixed))
      (HttpRequestBodyFixedInputExceedsRemaining)
      (HttpRequestBodyPush)
      one)
    (expect-frame (push (&mut exact) "x") 1 "x")
    (expect-error
      (push (&mut exact) "")
      (HttpRequestBodyFixedAwaitingFinish)
      (HttpRequestBodyPush)
      one))
  (let
    [limits : body.HttpRequestBodyLimits
      (body.HttpRequestBodyLimits 1 0 0 0 0 0 0 0)]
    [input-limited : body.HttpRequestBodyEncoder
      (start (HttpRequestPlanFixed 3) limits)]
    [frame-limited : body.HttpRequestBodyEncoder
      (start (HttpRequestPlanFixed 3) limits)]
    [zero : body.HttpRequestBodyProgress (body.HttpRequestBodyProgress 0 0 0 0)]
    (expect-error
      (push (&mut input-limited) "ab")
      (HttpRequestBodyInputLimit)
      (HttpRequestBodyPush)
      zero)
    (expect-error
      (push (&mut frame-limited) "a")
      (HttpRequestBodyFrameLimit)
      (HttpRequestBodyPush)
      zero))
  (let
    [limits : body.HttpRequestBodyLimits (body.default-request-body-limits)]
    [none : body.HttpRequestBodyEncoder (start (HttpRequestPlanNone) limits)]
    [fixed : body.HttpRequestBodyEncoder
      (start (HttpRequestPlanFixed 0) limits)]
    [trailers : http.HttpHeaders (one-field "X-Test" "v")]
    [rules : policy.HttpTrailerPolicy (policy.trailer-policy-empty)]
    [zero : body.HttpRequestBodyProgress (body.HttpRequestBodyProgress 0 0 0 0)]
    (expect-error
      (body.request-body-finish (&mut none) (& trailers) (& rules))
      (HttpRequestBodyUnexpectedTrailers)
      (HttpRequestBodyFinish)
      zero)
    (expect-error
      (body.request-body-finish (&mut fixed) (& trailers) (& rules))
      (HttpRequestBodyUnexpectedTrailers)
      (HttpRequestBodyFinish)
      zero)))

(define (chunk-boundary [cap : i64] [expected : i64] [size-text : String]) : unit
  (let
    [encoder : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 260 cap 2 32 0 0 0 0))]
    [input : byte_buf.ByteBuf (byte_buf.with-capacity 260)]
    [index : i64 0]
    (while (< index 260)
      (set! input (byte_buf.push input (cast 120 : u8)))
      (set! index (+ index 1)))
    (match (body.request-body-push (&mut encoder) (byte_buf.as-bytes (& input)))
      [(HttpRequestBodyFrame count frame)
        (let
          [digits : i64 (string-length size-text)]
          [wire-length : i64 (+ (+ expected digits) 4)]
          [wire : (& frame bytes) (byte_buf.as-bytes (& frame))]
          (assert.assert-i64-eq count expected "largest chunk prefix")
          (assert.assert-i64-eq
            (byte_buf.capacity frame)
            wire-length
            "exact chunk capacity")
          (assert.assert-i64-eq
            (byte_buf.bytes-length wire)
            wire-length
            "chunk wire size")
          (assert.assert-string-eq
            (&
              (byte_buf.bytes-to-string
                (byte_buf.bytes-slice-view wire 0 digits)))
            (& size-text)
            "canonical hex")
          (assert.assert-string-eq
            (&
              (byte_buf.bytes-to-string
                (byte_buf.bytes-slice-view wire digits 2)))
            (& "\r\n")
            "size delimiter")
          (assert.assert-string-eq
            (&
              (byte_buf.bytes-to-string
                (byte_buf.bytes-slice-view wire (- wire-length 2) 2)))
            (& "\r\n")
            "payload delimiter")
          (set! index 0)
          (while (< index count)
            (assert.assert-i64-eq
              (cast (byte_buf.bytes-ref wire (+ (+ digits 2) index)) : i64)
              120
              "chunk payload")
            (set! index (+ index 1))))]
      [_ (io.panic "expected bounded chunk")])))

(test
  http-request-body-chunk-boundaries
  (chunk-boundary 6 1 "1")
  (chunk-boundary 20 15 "f")
  (chunk-boundary 21 15 "f")
  (chunk-boundary 22 16 "10")
  (chunk-boundary 261 255 "ff")
  (chunk-boundary 262 255 "ff")
  (chunk-boundary 263 256 "100")
  (chunk-boundary 1024 260 "104"))

(test
  http-request-body-chunk-progress
  (let
    [encoder : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 5 8 3 15 0 0 0 0))]
    [before : arena.ArenaMark (arena.mark)]
    (expect-no-frame (push (&mut encoder) ""))
    (assert.assert-true
      (arena.mark-eq? before (arena.mark))
      "empty chunked push allocates nothing")
    (expect-frame (push (&mut encoder) "abcde") 3 "3\r\nabc\r\n")
    (expect-no-frame (push (&mut encoder) ""))
    (assert.assert-true
      (progress-eq?
        (& encoder.progress)
        (& (body.HttpRequestBodyProgress 3 8 5 1)))
      "first chunk totals")
    (expect-frame (push (&mut encoder) "de") 2 "2\r\nde\r\n")
    (expect-frame (finish-empty (&mut encoder)) 0 "0\r\n\r\n")
    (assert.assert-true
      (progress-eq?
        (& encoder.progress)
        (& (body.HttpRequestBodyProgress 5 20 15 3)))
      "terminal totals")
    (expect-error
      (finish-empty (&mut encoder))
      (HttpRequestBodyAlreadyComplete)
      (HttpRequestBodyFinish)
      (body.HttpRequestBodyProgress 5 20 15 3)))
  (let
    [encoder : body.HttpRequestBodyEncoder
      (start-chunked (body.default-request-body-limits))]
    (expect-frame (finish-empty (&mut encoder)) 0 "0\r\n\r\n")
    (expect-error
      (push (&mut encoder) "x")
      (HttpRequestBodyAlreadyComplete)
      (HttpRequestBodyPush)
      (body.HttpRequestBodyProgress 0 5 5 1))))

(test
  http-request-body-chunk-limits
  (let
    [frame : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 1 5 1 5 0 0 0 0))]
    [input : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 1 8 2 10 0 0 0 0))]
    [chunks : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 1 6 1 10 0 0 0 0))]
    [overhead : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 1 6 2 9 0 0 0 0))]
    [zero : body.HttpRequestBodyProgress (body.HttpRequestBodyProgress 0 0 0 0)]
    [one : body.HttpRequestBodyProgress (body.HttpRequestBodyProgress 1 6 5 1)]
    (expect-error
      (push (&mut frame) "x")
      (HttpRequestBodyFrameLimit)
      (HttpRequestBodyPush)
      zero)
    (expect-error
      (push (&mut input) "xy")
      (HttpRequestBodyInputLimit)
      (HttpRequestBodyPush)
      zero)
    (expect-frame (push (&mut chunks) "x") 1 "1\r\nx\r\n")
    (expect-error
      (push (&mut chunks) "y")
      (HttpRequestBodyChunkLimit)
      (HttpRequestBodyPush)
      one)
    (expect-frame (push (&mut overhead) "x") 1 "1\r\nx\r\n")
    (expect-error
      (finish-empty (&mut overhead))
      (HttpRequestBodyOverheadLimit)
      (HttpRequestBodyFinish)
      one))
  (let
    [chunks : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 0 5 0 5 0 0 0 0))]
    [frame : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 0 4 1 5 0 0 0 0))]
    [zero : body.HttpRequestBodyProgress (body.HttpRequestBodyProgress 0 0 0 0)]
    (expect-error
      (finish-empty (&mut chunks))
      (HttpRequestBodyChunkLimit)
      (HttpRequestBodyFinish)
      zero)
    (expect-error
      (finish-empty (&mut frame))
      (HttpRequestBodyFrameLimit)
      (HttpRequestBodyFinish)
      zero)))

(define (expect-trailer-error
  [declared : http.HttpHeaderNameSet]
  [rules : (& policy.HttpTrailerPolicy)]
  [trailers : (& http.HttpHeaders)]
  [kind : body.HttpRequestBodyErrorKind]) : unit
  (let
    [encoder : body.HttpRequestBodyEncoder
      (start
        (HttpRequestPlanChunked (Http11ChunkedAuthorized) declared)
        (body.default-request-body-limits))]
    [progress : body.HttpRequestBodyProgress
      (body.HttpRequestBodyProgress 1 6 5 1)]
    (expect-frame (push (&mut encoder) "x") 1 "1\r\nx\r\n")
    (let
      [before : arena.ArenaMark (arena.mark)]
      (expect-error
        (body.request-body-finish (&mut encoder) trailers rules)
        kind
        (HttpRequestBodyFinish)
        progress)
      (assert.assert-true
        (arena.mark-eq? before (arena.mark))
        "invalid trailers allocate nothing"))
    (expect-error
      (push (&mut encoder) "y")
      kind
      (HttpRequestBodyFinish)
      progress)))

(test
  http-request-body-corrupt-policy
  (let
    [rules : policy.HttpTrailerPolicy
      (allow
        (policy.trailer-policy-empty)
        "x"
        (HttpHeaderPublic)
        (HttpTrailerAtMostOnce))]
    (let
      [entry : (&mut rules policy.HttpTrailerPolicyEntry)
        (&mut (array-ref rules.slots 0))]
      (set! entry.name.bytes.len (+ 1 (array-length entry.name.bytes.slots))))
    (expect-trailer-error
      (declare (http.header-name-set-empty) "x")
      (& rules)
      (& (one-field "x" "value"))
      (HttpRequestBodyTrailerRejected
        (policy.HttpTrailerError (HttpTrailerCorruptPolicy) 0 0)))))

(test
  http-request-body-trailer-policy
  (let
    [rules : policy.HttpTrailerPolicy
      (allow
        (allow
          (policy.trailer-policy-empty)
          "x-one"
          (HttpHeaderPublic)
          (HttpTrailerAtMostOnce))
        "x-list"
        (HttpHeaderSensitive)
        (HttpTrailerRepeatableList))]
    [declared : http.HttpHeaderNameSet
      (declare (declare (http.header-name-set-empty) "X-One") "X-LIST")]
    [one : http.HttpHeaders (one-field "x-One" "value")]
    [duplicate : http.HttpHeaders
      (http.headers-append
        (one-field "X-One" "v")
        (field "x-one" "w" (HttpHeaderPublic)))]
    [forbidden : http.HttpHeaders (one-field "Host" "example.test")]
    [wrong-sensitivity : http.HttpHeaders (one-field "X-List" "hidden")]
    [invalid-value : http.HttpHeaders (one-field "X-One" "a\r\nb")]
    (expect-trailer-error
      (http.header-name-set-empty)
      (& rules)
      (& one)
      (HttpRequestBodyTrailerRejected
        (policy.HttpTrailerError (HttpTrailerUndeclaredName) 0 0)))
    (expect-trailer-error
      (declare (http.header-name-set-empty) "x-one")
      (& (policy.trailer-policy-empty))
      (& one)
      (HttpRequestBodyTrailerRejected
        (policy.HttpTrailerError (HttpTrailerUnapprovedName) 0 0)))
    (expect-trailer-error
      (declare (http.header-name-set-empty) "host")
      (& rules)
      (& forbidden)
      (HttpRequestBodyTrailerRejected
        (policy.HttpTrailerError (HttpTrailerForbiddenName) 0 0)))
    (expect-trailer-error
      (declare (http.header-name-set-empty) "X-One")
      (& rules)
      (& duplicate)
      (HttpRequestBodyTrailerRejected
        (policy.HttpTrailerError (HttpTrailerDuplicateField) 1 10)))
    (expect-trailer-error
      (declare (http.header-name-set-empty) "x-list")
      (& rules)
      (& wrong-sensitivity)
      (HttpRequestBodyTrailerRejected
        (policy.HttpTrailerError (HttpTrailerSensitivityMismatch) 0 0)))
    (expect-trailer-error
      (declare (http.header-name-set-empty) "x-one")
      (& rules)
      (& invalid-value)
      (HttpRequestBodyTrailerRejected
        (policy.HttpTrailerError
          (HttpTrailerInvalidField (HttpInvalidControlByte))
          0
          8)))
    (let
      [trailers : http.HttpHeaders
        (http.headers-append
          (http.headers-append
            (one-field "X-One" "hello")
            (field "X-List" "a" (HttpHeaderSensitive)))
          (field "x-list" "b" (HttpHeaderSensitive)))]
      [wire : String "0\r\nX-One: hello\r\nX-List: a\r\nx-list: b\r\n\r\n"]
      [wire-size : i64 (string-length wire)]
      [limits : body.HttpRequestBodyLimits
        (body.HttpRequestBodyLimits
          0
          wire-size
          1
          wire-size
          12
          3
          10
          (- wire-size 5))]
      [encoder : body.HttpRequestBodyEncoder
        (start
          (HttpRequestPlanChunked (Http11ChunkedAuthorized) declared)
          limits)]
      (expect-frame
        (body.request-body-finish (&mut encoder) (& trailers) (& rules))
        0
        wire)
      (assert.assert-true
        (progress-eq?
          (& encoder.progress)
          (& (body.HttpRequestBodyProgress 0 wire-size wire-size 1)))
        "trailer bytes are overhead"))))

(define (terminal-limit
  [limits : body.HttpRequestBodyLimits]
  [kind : body.HttpRequestBodyErrorKind]) : unit
  (let
    [trailers : http.HttpHeaders
      (http.headers-append
        (one-field "X-One" "a")
        (field "x-one" "b" (HttpHeaderPublic)))]
    [rules : policy.HttpTrailerPolicy
      (allow
        (policy.trailer-policy-empty)
        "x-one"
        (HttpHeaderPublic)
        (HttpTrailerRepeatableSeparate))]
    [declared : http.HttpHeaderNameSet
      (declare (http.header-name-set-empty) "X-One")]
    [encoder : body.HttpRequestBodyEncoder
      (start (HttpRequestPlanChunked (Http11ChunkedAuthorized) declared) limits)]
    (expect-frame (push (&mut encoder) "x") 1 "1\r\nx\r\n")
    (let
      [before : arena.ArenaMark (arena.mark)]
      (expect-error
        (body.request-body-finish (&mut encoder) (& trailers) (& rules))
        kind
        (HttpRequestBodyFinish)
        (body.HttpRequestBodyProgress 1 6 5 1))
      (assert.assert-true
        (arena.mark-eq? before (arena.mark))
        "failed terminal preflight allocates nothing"))))

(test
  http-request-body-terminal-preflight
  (terminal-limit
    (body.HttpRequestBodyLimits 1 24 2 30 8 2 6 20)
    (HttpRequestBodyFrameLimit))
  (terminal-limit
    (body.HttpRequestBodyLimits 1 25 2 30 7 2 6 20)
    (HttpRequestBodyTrailerLineLimit))
  (terminal-limit
    (body.HttpRequestBodyLimits 1 25 2 30 8 1 6 20)
    (HttpRequestBodyTrailerCountLimit))
  (terminal-limit
    (body.HttpRequestBodyLimits 1 25 2 30 8 2 5 20)
    (HttpRequestBodyTrailerFieldLimit))
  (terminal-limit
    (body.HttpRequestBodyLimits 1 25 2 30 8 2 6 19)
    (HttpRequestBodyTrailerTotalLimit))
  (terminal-limit
    (body.HttpRequestBodyLimits 1 25 2 29 8 2 6 20)
    (HttpRequestBodyOverheadLimit)))

(define (counter-overflow
  [progress : body.HttpRequestBodyProgress]
  [finish : bool]) : unit
  (let
    [limit : i64 9223372036854775807]
    [encoder : body.HttpRequestBodyEncoder
      (start-chunked (body.HttpRequestBodyLimits 1 6 limit limit 0 0 0 0))]
    [trailers : http.HttpHeaders (http.headers-empty)]
    [rules : policy.HttpTrailerPolicy (policy.trailer-policy-empty)]
    [before : arena.ArenaMark (arena.mark)]
    (set! encoder.progress progress)
    (if finish
      (expect-error
        (body.request-body-finish (&mut encoder) (& trailers) (& rules))
        (HttpRequestBodyCounterOverflow)
        (HttpRequestBodyFinish)
        progress)
      (expect-error
        (push (&mut encoder) "x")
        (HttpRequestBodyCounterOverflow)
        (HttpRequestBodyPush)
        progress))
    (assert.assert-true
      (arena.mark-eq? before (arena.mark))
      "counter overflow precedes allocation")))

(test
  http-request-body-counter-boundaries
  (let
    [max : i64 9223372036854775807]
    (counter-overflow (body.HttpRequestBodyProgress max 0 0 0) false)
    (counter-overflow (body.HttpRequestBodyProgress 0 (- max 5) 0 0) false)
    (counter-overflow (body.HttpRequestBodyProgress 0 0 (- max 4) 0) true)
    (counter-overflow (body.HttpRequestBodyProgress 0 0 0 max) true)
    (let
      [encoder : body.HttpRequestBodyEncoder
        (start-chunked (body.HttpRequestBodyLimits 1 6 max max 0 0 0 0))]
      (set!
        encoder.progress
        (body.HttpRequestBodyProgress (- max 1) (- max 6) (- max 5) (- max 1)))
      (expect-frame (push (&mut encoder) "x") 1 "1\r\nx\r\n")
      (assert.assert-true
        (progress-eq?
          (& encoder.progress)
          (& (body.HttpRequestBodyProgress max max max max)))
        "counter exact i64 boundary"))))

(define (expect-init-error
  [plan : http.HttpRequestBodyPlan]
  [limits : body.HttpRequestBodyLimits]
  [kind : body.HttpRequestBodyErrorKind]) : unit
  (match (body.request-body-encoder-new plan limits)
    [(HttpRequestBodyNewErr error)
      (expect-error
        (body.HttpRequestBodyErr error)
        kind
        (HttpRequestBodyInit)
        (body.HttpRequestBodyProgress 0 0 0 0))]
    [_ (io.panic "invalid encoder configuration accepted")]))

(test
  http-request-body-configuration
  (expect-init-error
    (HttpRequestPlanNone)
    (body.HttpRequestBodyLimits -1 0 0 0 0 0 0 0)
    (HttpRequestBodyInvalidLimits))
  (expect-init-error
    (HttpRequestPlanNone)
    (body.HttpRequestBodyLimits 0 -1 0 0 0 0 0 0)
    (HttpRequestBodyInvalidLimits))
  (expect-init-error
    (HttpRequestPlanNone)
    (body.HttpRequestBodyLimits 0 0 -1 0 0 0 0 0)
    (HttpRequestBodyInvalidLimits))
  (expect-init-error
    (HttpRequestPlanNone)
    (body.HttpRequestBodyLimits 0 0 0 -1 0 0 0 0)
    (HttpRequestBodyInvalidLimits))
  (expect-init-error
    (HttpRequestPlanNone)
    (body.HttpRequestBodyLimits 0 0 0 0 -1 0 0 0)
    (HttpRequestBodyInvalidLimits))
  (expect-init-error
    (HttpRequestPlanNone)
    (body.HttpRequestBodyLimits 0 0 0 0 0 -1 0 0)
    (HttpRequestBodyInvalidLimits))
  (expect-init-error
    (HttpRequestPlanNone)
    (body.HttpRequestBodyLimits 0 0 0 0 0 0 -1 0)
    (HttpRequestBodyInvalidLimits))
  (expect-init-error
    (HttpRequestPlanNone)
    (body.HttpRequestBodyLimits 0 0 0 0 0 0 0 -1)
    (HttpRequestBodyInvalidLimits))
  (expect-init-error
    (HttpRequestPlanFixed -1)
    (body.default-request-body-limits)
    (HttpRequestBodyInvalidPlan))
  (expect-init-error
    (HttpRequestPlanChunked
      (Http11ChunkedAuthorized)
      (http.HttpHeaderNameSet (__tl_make-array byte_buf.ByteBuf 0) 1))
    (body.default-request-body-limits)
    (HttpRequestBodyInvalidPlan)))

(test
  http-request-body-checked-head-plan
  (let
    [headers : http.HttpHeaders
      (http.headers-append
        (one-field "Host" "example.test")
        (field "Trailer" "X-One" (HttpHeaderPublic)))]
    [rules : policy.HttpTrailerPolicy
      (allow
        (policy.trailer-policy-empty)
        "x-one"
        (HttpHeaderPublic)
        (HttpTrailerAtMostOnce))]
    (match (head.serialize-request-head
      (http.HttpMethod (byte_buf.from-string "POST"))
      (http.HttpRequestTarget (byte_buf.from-string "/"))
      headers
      (HttpRequestBodyChunked (Http11ChunkedAuthorized))
      (http.default-head-limits))
      [(HttpRequestSerializeOk checked)
        (let
          [encoder : body.HttpRequestBodyEncoder
            (start checked.body-plan (body.default-request-body-limits))]
          [trailers : http.HttpHeaders (one-field "x-one" "ok")]
          (expect-frame (push (&mut encoder) "a") 1 "1\r\na\r\n")
          (expect-frame
            (body.request-body-finish (&mut encoder) (& trailers) (& rules))
            0
            "0\r\nx-one: ok\r\n\r\n"))]
      [_ (io.panic "checked request plan failed")])))