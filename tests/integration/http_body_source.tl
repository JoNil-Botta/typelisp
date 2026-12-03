(import stdlib.arena)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net.http_body_source as body)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)
(import stdlib.test)

(define (ready [opened : (body.HttpBodySourceNew input)]) : (body.HttpBodySource
    input)
  (match opened
    [(HttpBodySourceReady source) source]
    [_ (io.panic "source rejected")]))

(define (cancel) : body.HttpBodyCancellation
  (body.body-cancellation false))

(define (scratch [length : i64]) : buf.ByteBuf
  (buf.from-array (__tl_make-array u8 length)))

(define (fill
  [source : (&mut (body.HttpBodySource input))]
  [out : (&mut buf.ByteBuf)]) : body.HttpBodyFill
  (body.body-fill! source (buf.as-mut-bytes out) (cancel)))

(define (assert-finish-empty [source : (&mut (body.HttpBodySource input))]) : unit
  (match (body.body-finish! source (& (policy.trailer-policy-empty)) (cancel))
    [(HttpBodyFinished trailers (HttpBodyClosed))
      (test.assert-i64-eq
        (body.body-trailer-fields (& trailers)).len
        0
        "empty trailers")]
    [_ (io.panic "empty finish failed")]))

(define (empty-fixtures) : unit
  (let
    [absent (http.HttpRequestPlanNone)]
    [zero (http.HttpRequestPlanFixed 0)]
    [exact (http.HttpRequestPlanFixed 1)]
    [unknown
      (http.HttpRequestPlanChunked
        (http.Http11ChunkedAuthorized)
        (http.header-name-set-empty))]
    [limits (body.default-source-limits)]
    [none (body.body-descriptor (& absent) limits (http.HttpHeaderPublic))]
    [empty (body.body-descriptor (& zero) limits (http.HttpHeaderPublic))]
    [nonempty (body.body-descriptor (& exact) limits (http.HttpHeaderPublic))]
    [chunked (body.body-descriptor (& unknown) limits (http.HttpHeaderPublic))]
    [steps : (Array body.HttpBodyScriptStep 1) (array (body.HttpBodyScriptEnd))]
    [done (body.HttpBodyProducerTrailers (http.headers-empty))]
    [out (scratch 2)]
    (test.assert-true
      (body.body-matches-plan? (& none) (& absent))
      "no-body framing")
    (test.assert-true
      (body.body-matches-plan? (& empty) (& zero))
      "zero framing")
    (test.assert-true
      (body.body-matches-plan? (& chunked) (& unknown))
      "empty chunked framing")
    (test.assert-true
      (not (body.body-matches-plan? (& none) (& zero)))
      "absence and zero differ")
    (test.assert-true
      (not (body.body-matches-plan? (& empty) (& exact)))
      "fixed length must match")
    (test.assert-true
      (not (body.body-matches-plan? (& chunked) (& zero)))
      "chunked and fixed differ")
    (match (body.body-one-shot none)
      [(HttpBodyNoBody) unit]
      [_ (io.panic "missing no-body capability")])
    (match (body.body-one-shot empty)
      [(HttpBodyTrivialZero) unit]
      [_ (io.panic "missing exact-zero capability")])
    (match (body.body-one-shot nonempty)
      [(HttpBodyOneShot descriptor)
        (test.assert-true
          (body.body-matches-plan? (& descriptor) (& exact))
          "nonempty exact descriptor stays one shot")]
      [_ (io.panic "nonempty exact body must be one shot")])
    (match (body.body-one-shot chunked)
      [(HttpBodyOneShot _) unit]
      [_ (io.panic "missing one-shot capability")])
    (match (body.body-bytes-factory
      (buf.str-as-bytes "")
      limits
      (http.HttpHeaderPublic)
      1)
      [(HttpBodyFactoryReady factory (HttpBodyTrivialZero))
        (match (body.body-factory-close factory)
          [(HttpBodyClosed) unit]
          [_ (io.panic "empty bytes factory close failed")])]
      [_ (io.panic "empty bytes factory must yield exact-zero capability")])
    (with
      ([a (ready (body.body-empty none)) body.cleanup-body-source]
        [b (ready (body.body-empty empty)) body.cleanup-body-source]
        [c
          (ready
            (body.body-script
              chunked
              (body.HttpBodyScript
                (slice-view steps 0 1)
                (& done)
                (cast 0 : u16))))
          body.cleanup-body-source])
      (match (fill (&mut a) (&mut out))
        [(HttpBodyFillEnd) unit]
        [_ (io.panic "absent EOF")])
      (match (fill (&mut b) (&mut out))
        [(HttpBodyFillEnd) unit]
        [_ (io.panic "zero EOF")])
      (match (fill (&mut c) (&mut out))
        [(HttpBodyFillEnd) unit]
        [_ (io.panic "chunked EOF")])
      (assert-finish-empty (&mut a))
      (assert-finish-empty (&mut b))
      (assert-finish-empty (&mut c))
      (match (body.body-finish!
        (&mut c)
        (& (policy.trailer-policy-empty))
        (cancel))
        [(HttpBodyFinishErr (HttpBodyWrongPhase) (HttpBodyAlreadyClosed)) unit]
        [_ (io.panic "repeated finish reached producer")]))
    (with
      ([live (ready (body.body-empty empty)) body.cleanup-body-source])
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillEnd) unit]
        [_ (io.panic "empty probe failed")])
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillErr (HttpBodyWrongPhase) (HttpBodyClosed)) unit]
        [_ (io.panic "fill after EOF reached the producer")])
      (test.assert-i64-eq
        (body.source-counts (& live)).fills
        1
        "only one EOF probe"))))

(define callback-mode : i64
  0)
(define callback-fills : i64
  0)
(define callback-finishes : i64
  0)
(define callback-order : i64
  0)
(define callback-creates : i64
  0)

(define (callback-fill [context : i64] [out : (&mut bytes)]) : body.HttpBodyProducerFill
  (set! callback-fills (+ callback-fills 1))
  (test.assert-true (>= context 1) "callback context")
  (buf.bytes-set! out 0 (cast 120 : u8))
  (cond
    [(= callback-mode 0) (body.HttpBodyEndReady)]
    [(= callback-mode 1) (body.HttpBodyProduced 1)]
    [(= callback-mode 2) (body.HttpBodyProduced 0)]
    [(= callback-mode 3)
      (body.HttpBodyProduced (+ 1 (buf.bytes-mut-length out)))]
    [(= callback-mode 4) (body.HttpBodyProducerFailure (cast 7 : u16))]
    [(= callback-mode 8) (body.HttpBodyProduced 9223372036854775807)]
    [else (body.HttpBodyProducerCanceled)]))

(define (callback-finish [_context : i64]) : body.HttpBodyProducerFinish
  (set! callback-finishes (+ callback-finishes 1))
  (cond
    [(= callback-mode 0) (body.HttpBodyProducerTrailers (http.headers-empty))]
    [(= callback-mode 1) (body.HttpBodyFinalizeFailure (cast 8 : u16))]
    [else (body.HttpBodyFinalizeCanceled)]))

(define (callback-close [context : i64]) : u16
  (set! callback-order (+ (* callback-order 10) context))
  (cast 9 : u16))

(define (callback-canceled [_context : i64]) : bool
  (> callback-fills 0))

(define (callback-finalize-canceled [_context : i64]) : bool
  (> callback-finishes 0))

(define (open-custom
  [descriptor : (body.HttpBodyDescriptor input)]
  [context : i64]) : (body.HttpBodySourceNew input)
  (unsafe
    (body.body-custom
      descriptor
      context
      callback-fill
      callback-finish
      callback-close)))

(define (reset-callback [mode : i64]) : unit
  (set! callback-mode mode)
  (set! callback-fills 0)
  (set! callback-finishes 0)
  (set! callback-order 0)
  (set! callback-creates 0))

(define (assert-staging-prefix [output : (& buf.ByteBuf)] [cleared : i64]) : unit
  (for [index (iterator.range 0 (buf.len output))]
    (test.assert-i64-eq
      (cast (buf.ref output index) : i64)
      (if (< index cleared)
        0
        (cast (buf.bytes-ref (buf.str-as-bytes "dirty") index) : i64))
      "only the offered sensitive bytes are wiped")))

(define (failed-fill-fixtures) : unit
  (let
    [plan (http.HttpRequestPlanFixed 1)]
    [longer (http.HttpRequestPlanFixed 3)]
    [limits (body.default-source-limits)]
    [descriptor
      (body.body-descriptor (& plan) limits (http.HttpHeaderSensitive))]
    [capped
      (begin
        (set! limits.max-fill-bytes 2)
        (body.body-descriptor (& longer) limits (http.HttpHeaderSensitive)))]
    (for [mode (iterator.range 0 9)]
      (reset-callback mode)
      (with
        ([live
            (ready
              (open-custom
                (if (= mode 4)
                  capped
                  descriptor)
                1))
            body.cleanup-body-source])
        (let
          [out (buf.from-string "dirty")]
          [signal
            (cond
              [(= mode 5) (body.body-cancellation true)]
              [(= mode 6)
                (unsafe
                  (body.body-cancellation-custom 0 callback-canceled))]
              [else (cancel)])]
          (when (= mode 6) (set! callback-mode 1))
          (match (body.body-fill!
            (&mut live)
            (buf.as-mut-bytes (&mut out))
            signal)
            [(HttpBodyFillOk 1)
              (test.assert-i64-eq mode 1 "only valid positive progress commits")
              (match (fill (&mut live) (&mut out))
                [(HttpBodyFillErr (HttpBodyOverproduced) (HttpBodyCloseError 9))
                  unit]
                [_ (io.panic "EOF probe must detect overproduction")])]
            [(HttpBodyFillErr error (HttpBodyCloseError 9))
              (match error
                [(HttpBodyUnderproduced)
                  (test.assert-i64-eq mode 0 "early EOF")]
                [(HttpBodyInvalidCount)
                  (test.assert-true
                    (or (= mode 2) (= mode 3) (= mode 8))
                    "invalid count")]
                [(HttpBodyFillError 7)
                  (test.assert-i64-eq mode 4 "write then error")]
                [(HttpBodyCanceled)
                  (test.assert-true
                    (and (>= mode 5) (<= mode 7))
                    "cancellation")]
                [_ (io.panic "wrong source error")])]
            [_ (io.panic "unexpected fill result")])
          (assert-staging-prefix
            (& out)
            (cond [(= mode 4) 2] [(= mode 5) 0] [else 1]))
          (test.assert-i64-eq
            callback-fills
            (cond [(= mode 1) 2] [(= mode 5) 0] [else 1])
            "finite callback work")
          (test.assert-i64-eq
            (body.source-counts (& live)).produced
            (if (= mode 1)
              1
              0)
            "only valid progress committed")
          (match (fill (&mut live) (&mut out))
            [(HttpBodyFillErr (HttpBodyWrongPhase) (HttpBodyAlreadyClosed))
              unit]
            [_ (io.panic "fill after failure did not reject")])))
      (test.assert-i64-eq callback-finishes 0 "fill failure skips finalize")
      (test.assert-i64-eq
        callback-order
        1
        "explicit and lexical cleanup run once"))))

(define (sensitive-eof-probe-fixture) : unit
  (reset-callback 1)
  (let
    [plan (http.HttpRequestPlanFixed 1)]
    [descriptor
      (body.body-descriptor
        (& plan)
        (body.default-source-limits)
        (http.HttpHeaderSensitive))]
    [out (buf.from-string "dirty")]
    (with
      ([live (ready (open-custom descriptor 1)) body.cleanup-body-source])
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillOk 1) unit]
        [_ (io.panic "expected the exact byte before probing")])
      (set! callback-mode 0)
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillEnd) (assert-staging-prefix (& out) 1)]
        [_ (io.panic "expected a sensitive EOF probe")]))))

(define (leave-early [source : (body.HttpBodySource input)]) : i64
  (with
    ([live source body.cleanup-body-source])
    (let
      [out (scratch 1)]
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillOk 1) (return 42)]
        [_ 0]))))

(define (terminal-fixtures) : unit
  (let
    [plan (http.HttpRequestPlanFixed 1)]
    [descriptor
      (body.body-descriptor
        (& plan)
        (body.default-source-limits)
        (http.HttpHeaderPublic))]
    (reset-callback 1)
    (test.assert-i64-eq
      (leave-early (ready (open-custom descriptor 1)))
      42
      "recoverable early return")
    (test.assert-i64-eq callback-finishes 0 "early return skips trailers")
    (test.assert-i64-eq callback-order 1 "recoverable early return closes once")
    (reset-callback 0)
    (with
      ([live (ready (open-custom descriptor 1)) body.cleanup-body-source])
      (match (body.body-finish!
        (&mut live)
        (& (policy.trailer-policy-empty))
        (cancel))
        [(HttpBodyFinishErr (HttpBodyWrongPhase) (HttpBodyCloseError 9)) unit]
        [_ (io.panic "finish before EOF did not reject")]))
    (test.assert-i64-eq
      callback-finishes
      0
      "early finalize did not call implementation")
    (test.assert-i64-eq callback-order 1 "early finalize closes once")
    (for [scenario (iterator.range 0 4)]
      (reset-callback 1)
      (with
        ([live (ready (open-custom descriptor 1)) body.cleanup-body-source])
        (let
          [out (scratch 1)]
          [signal
            (if (= scenario 3)
              (unsafe
                (body.body-cancellation-custom 0 callback-finalize-canceled))
              (cancel))]
          (match (fill (&mut live) (&mut out))
            [(HttpBodyFillOk 1) unit]
            [_ (io.panic "finalize fixture progress")])
          (set! callback-mode 0)
          (match (fill (&mut live) (&mut out))
            [(HttpBodyFillEnd) unit]
            [_ (io.panic "finalize fixture EOF")])
          (set!
            callback-mode
            (if (= scenario 3)
              0
              scenario))
          (match (body.body-finish!
            (&mut live)
            (& (policy.trailer-policy-empty))
            signal)
            [(HttpBodyFinished _ (HttpBodyCloseError 9))
              (test.assert-i64-eq
                scenario
                0
                "finish success retains close error")]
            [(HttpBodyFinishErr
                (HttpBodyFinalizeError 8)
                (HttpBodyCloseError 9))
              (test.assert-i64-eq scenario 1 "both finish and cleanup outcomes")]
            [(HttpBodyFinishErr (HttpBodyCanceled) (HttpBodyCloseError 9))
              (test.assert-true (>= scenario 2) "finalize cancellation")]
            [_ (io.panic "unexpected finalize outcome")])
          (test.assert-i64-eq callback-finishes 1 "one finalize callback")))
      (test.assert-i64-eq callback-order 1 "finalize and cleanup close once"))))

(define (factory-create-custom
  [context : i64]
  [descriptor : (body.HttpBodyDescriptor input)]) : (body.HttpBodySourceNew
    input)
  (test.assert-i64-eq context 2 "factory context")
  (set! callback-creates (+ callback-creates 1))
  (cond
    [(= callback-mode 0)
      (body.HttpBodySourceRejected
        (body.HttpBodyFillError (cast 3 : u16))
        (body.HttpBodyAlreadyClosed))]
    [(= callback-mode 1)
      (let
        [other : (body.HttpBodyDescriptor input)
          (body.HttpBodyDescriptor
            (body.HttpBodyExact 2)
            (body.default-source-limits)
            (http.HttpHeaderPublic))]
        (open-custom other 1))]
    [else (open-custom descriptor 1)]))

(define (factory-token [capability : (body.HttpBodyCapability input)]) : body.HttpBodyReplayToken
  (match capability
    [(HttpBodyReplay replay) (body.body-replay-token replay)]
    [_ (io.panic "expected replay capability")]))

(define (check-factory-errors) : unit
  (let
    [plan (http.HttpRequestPlanFixed 1)]
    [descriptor
      (body.body-descriptor
        (& plan)
        (body.default-source-limits)
        (http.HttpHeaderPublic))]
    (reset-callback 0)
    (match (unsafe
      (body.body-custom-factory
        descriptor
        2
        factory-create-custom
        callback-close
        2))
      [(HttpBodyFactoryReady factory capability)
        (match capability
          [(HttpBodyReplay replay)
            (test.assert-true
              (body.body-matches-plan?
                (& (body.body-replay-descriptor replay))
                (& plan))
              "replay policy keeps the factory's descriptor")]
          [_ (io.panic "custom factory has no replay capability")])
        (let
          [token (factory-token capability)]
          (match (body.body-factory-create factory token (cancel))
            [(HttpBodyCreateFailed
              next
              (HttpBodyFactorySourceError
                (HttpBodyFillError 3)
                (HttpBodyAlreadyClosed)))
              (test.assert-i64-eq
                (body.body-factory-creates (& next))
                1
                "factory charges failed create")
              (set! callback-mode 1)
              (match (body.body-factory-create next token (cancel))
                [(HttpBodyCreateFailed
                  poisoned
                  (HttpBodyFactorySourceMismatch
                    (HttpBodyCloseError 9)
                    (HttpBodyCloseError 9)))
                  (test.assert-i64-eq
                    callback-order
                    12
                    "reject closes attempt before factory")
                  (test.assert-i64-eq
                    (body.body-factory-creates (& poisoned))
                    2
                    "factory counts mismatch")
                  (match (body.body-factory-create poisoned token (cancel))
                    [(HttpBodyCreateFailed dead (HttpBodyFactoryWrongToken))
                      (match (body.body-factory-close dead)
                        [(HttpBodyAlreadyClosed) unit]
                        [_ (io.panic "poison did not consume factory context")])]
                    [_ (io.panic "stale generation published")])]
                [_ (io.panic "mismatched source published")])]
            [_ (io.panic "factory failure published a source")]))]
      [_ (io.panic "custom factory rejected")])
    (test.assert-i64-eq
      callback-order
      12
      "poisoned factory cleanup is idempotent")))

(define (factory-canceled [_context : i64]) : bool
  (> callback-creates 0))

(define (check-factory-cleanup) : unit
  (let
    [plan (http.HttpRequestPlanFixed 1)]
    [descriptor
      (body.body-descriptor
        (& plan)
        (body.default-source-limits)
        (http.HttpHeaderPublic))]
    (reset-callback 2)
    (match (unsafe
      (body.body-custom-factory
        descriptor
        2
        factory-create-custom
        callback-close
        2))
      [(HttpBodyFactoryReady factory capability)
        (let
          [token (factory-token capability)]
          (match (body.body-factory-create
            factory
            token
            (body.body-cancellation true))
            [(HttpBodyCreateFailed next (HttpBodyFactoryCanceled))
              (test.assert-i64-eq callback-creates 0 "cancel before create")
              (match (body.body-factory-create
                next
                token
                (unsafe
                  (body.body-cancellation-custom 0 factory-canceled)))
                [(HttpBodyCreateFailed
                  next
                  (HttpBodyFactorySourceError
                    (HttpBodyCanceled)
                    (HttpBodyCloseError 9)))
                  (test.assert-i64-eq
                    callback-order
                    1
                    "late cancellation closes unpublished attempt")
                  (set! callback-order 0)
                  (match (body.body-factory-create next token (cancel))
                    [(HttpBodyCreated owner source)
                      (match (body.body-factory-close owner)
                        [(HttpBodyCloseError 9) unit]
                        [_ (io.panic "lost factory close error")])
                      (match (body.body-close source)
                        [(HttpBodyCloseError 9) unit]
                        [_ (io.panic "lost attempt close error")])
                      (test.assert-i64-eq
                        callback-order
                        21
                        "attempt closes after its factory")]
                    [_ (io.panic "create after cancellation failed")])]
                [_ (io.panic "late cancellation published an attempt")])]
            [_ (io.panic "early cancellation tried to create an attempt")]))]
      [_ (io.panic "cleanup factory rejected")])))

(define (assert-byte-attempt
  [source : (body.HttpBodySource input)]
  [capacity : i64]) : unit
  (with
    ([live source body.cleanup-body-source])
    (let
      [out (scratch capacity)]
      [at : i64 0]
      [expected (buf.from-string "abcde")]
      (while (< at 5)
        (match (fill (&mut live) (&mut out))
          [(HttpBodyFillOk count)
            (for [index (iterator.range 0 count)]
              (test.assert-i64-eq
                (cast (buf.ref (& out) index) : i64)
                (cast (buf.ref (& expected) (+ at index)) : i64)
                "immutable replay byte"))
            (set! at (+ at count))]
          [_ (io.panic "immutable replay produced no bytes")]))
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillEnd) (assert-finish-empty (&mut live))]
        [_ (io.panic "immutable replay had no EOF")]))))

(define (assert-replay
  [first : (body.HttpBodyFactory input)]
  [other : (body.HttpBodyFactory input)]
  [token : body.HttpBodyReplayToken]) : unit
  (match (body.body-factory-create other token (cancel))
    [(HttpBodyCreateFailed unused (HttpBodyFactoryWrongToken))
      (test.assert-i64-eq
        (body.body-factory-creates (& unused))
        0
        "wrong generation spends no fuel")
      (let
        [_closed (body.body-factory-close unused)]
        unit)]
    [_ (io.panic "wrong generation created source")])
  (match (body.body-factory-create first token (cancel))
    [(HttpBodyCreated next a)
      (match (body.body-factory-create next token (cancel))
        [(HttpBodyCreated last b)
          (match (body.body-factory-create last token (cancel))
            [(HttpBodyCreateFailed exhausted (HttpBodyFactoryCreateLimit))
              (let
                [_closed (body.body-factory-close exhausted)]
                unit)]
            [_ (io.panic "exhausted factory created source")])
          (assert-byte-attempt b 2)
          (assert-byte-attempt a 3)]
        [_ (io.panic "second immutable replay failed")])]
    [_ (io.panic "first immutable replay failed")]))

(define (check-byte-replay) : unit
  (let
    [data (buf.from-string "abcde")]
    [limits (body.default-source-limits)]
    (match (body.body-bytes-factory
      (buf.as-bytes (& data))
      limits
      (http.HttpHeaderPublic)
      2)
      [(HttpBodyFactoryReady first capability)
        (match (body.body-bytes-factory
          (buf.as-bytes (& data))
          limits
          (http.HttpHeaderPublic)
          2)
          [(HttpBodyFactoryReady other _)
            (assert-replay first other (factory-token capability))]
          [_ (io.panic "second immutable factory rejected")])]
      [_ (io.panic "first immutable factory rejected")])))

(define (large-script) : unit
  (let
    [plan
      (http.HttpRequestPlanChunked
        (http.Http11ChunkedAuthorized)
        (http.header-name-set-empty))]
    [total : i64 1048577]
    [limits (body.default-source-limits)]
    [ops : (Array body.HttpBodyScriptStep 1)
      (array (body.HttpBodyScriptRun (cast 120 : u8) total))]
    [terminal (body.HttpBodyProducerTrailers (http.headers-empty))]
    [out (scratch 31)]
    (set! limits.max-fill-bytes 31)
    (set! limits.max-bytes total)
    (with
      ([live
          (ready
            (body.body-script
              (body.body-descriptor (& plan) limits (http.HttpHeaderPublic))
              (body.HttpBodyScript
                (slice-view ops 0 1)
                (& terminal)
                (cast 0 : u16))))
          body.cleanup-body-source])
      (let
        [at : i64 0]
        [before (arena.mark)]
        (while (< at total)
          (match (fill (&mut live) (&mut out))
            [(HttpBodyFillOk count)
              (test.assert-true
                (and (> count 0) (<= count 31))
                "bounded scripted staging")
              (test.assert-i64-eq
                (cast (buf.ref (& out) (- count 1)) : i64)
                120
                "script byte")
              (set! at (+ at count))]
            [_ (io.panic "generated stream ended prematurely")]))
        (test.assert-true
          (arena.mark-eq? before (arena.mark))
          "generated fills allocate no body storage")
        (match (fill (&mut live) (&mut out))
          [(HttpBodyFillEnd) (assert-finish-empty (&mut live))]
          [_ (io.panic "generated stream did not end at cap")])
        (test.assert-i64-eq
          (body.source-counts (& live)).produced
          total
          "generated count")))))

(define (trailer
  [name : String]
  [value : String]
  [sensitivity : http.HttpHeaderSensitivity]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (buf.from-string name))
    (http.HttpHeaderValue (buf.from-string value))
    sensitivity))

(define (trailer-rules) : policy.HttpTrailerPolicy
  (match (policy.trailer-policy-add
    (policy.trailer-policy-empty)
    (http.HttpHeaderName (buf.from-string "x-proof"))
    (http.HttpHeaderSensitive)
    (policy.HttpTrailerRepeatableSeparate))
    [(HttpTrailerPolicyAddOk rules) rules]
    [_ (io.panic "trailer rules rejected")]))

(define (close-script-attempt
  [source : (body.HttpBodySource input)]
  [scenario : i64]) : unit
  (with
    ([live source body.cleanup-body-source])
    (let
      [out (scratch 3)]
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillOk 1)
          (test.assert-i64-eq
            (cast (buf.ref (& out) 0) : i64)
            97
            "short scripted fill")]
        [_ (io.panic "script produced no bytes")])
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillEnd) unit]
        [_ (io.panic "scripted explicit EOF missing")])
      (match (body.body-finish! (&mut live) (& (trailer-rules)) (cancel))
        [(HttpBodyFinished trailers (HttpBodyClosed))
          (test.assert-i64-eq scenario 0 "trailer success case")
          (let
            [fields (body.body-trailer-fields (& trailers))]
            (test.assert-i64-eq fields.len 2 "two ordered trailers")
            (test.assert-i64-eq
              (cast
                (buf.ref (& (array-ref fields.slots 0).value.bytes) 0)
                : i64)
              49
              "first terminal trailer")
            (test.assert-i64-eq
              (cast
                (buf.ref (& (array-ref fields.slots 1).value.bytes) 0)
                : i64)
              50
              "second terminal trailer"))]
        [(HttpBodyFinishErr (HttpBodyInvalidTrailers error) (HttpBodyClosed))
          (match (& error.kind)
            [(HttpTrailerSensitivityMismatch)
              (test.assert-i64-eq
                scenario
                1
                "sensitivity checked by shared policy")]
            [(HttpTrailerInvalidField _)
              (test.assert-i64-eq
                scenario
                2
                "trailer syntax checked by shared policy")]
            [(HttpTrailerUndeclaredName)
              (test.assert-i64-eq scenario 3 "undeclared trailers rejected")]
            [_ (io.panic "unexpected trailer policy error")])]
        [_ (io.panic "unexpected scripted terminal result")]))))

(define (scripted-replay
  [factory : (body.HttpBodyFactory input)]
  [token : body.HttpBodyReplayToken]) : unit
  (match (body.body-factory-create factory token (cancel))
    [(HttpBodyCreated next a)
      (close-script-attempt a 0)
      (match (body.body-factory-create next token (cancel))
        [(HttpBodyCreated last b)
          (let
            [_closed (body.body-factory-close last)]
            unit)
          (close-script-attempt b 0)]
        [_ (io.panic "second script replay failed")])]
    [_ (io.panic "first script replay failed")]))

(define (script-trailer-fixtures) : unit
  (let
    [name : String "x-proof"]
    [declared
      (http.header-name-set-add
        (http.header-name-set-empty)
        (buf.str-as-bytes (& name)))]
    [chunked
      (http.HttpRequestPlanChunked (http.Http11ChunkedAuthorized) declared)]
    [other
      (http.HttpRequestPlanChunked
        (http.Http11ChunkedAuthorized)
        (http.header-name-set-empty))]
    [steps : (Array body.HttpBodyScriptStep 2)
      (array (body.HttpBodyScriptRun (cast 97 : u8) 1) (body.HttpBodyScriptEnd))]
    [limits (body.default-source-limits)]
    (for [scenario (iterator.range 0 4)]
      (let
        [fields
          (http.headers-append
            (http.headers-append
              (http.headers-empty)
              (trailer
                "x-proof"
                (if (= scenario 2)
                  "\r"
                  "1")
                (if (= scenario 1)
                  (http.HttpHeaderPublic)
                  (http.HttpHeaderSensitive))))
            (trailer "x-proof" "2" (http.HttpHeaderSensitive)))]
        [terminal (body.HttpBodyProducerTrailers fields)]
        [script
          (body.HttpBodyScript
            (slice-view steps 0 2)
            (& terminal)
            (cast 0 : u16))]
        [descriptor
          (if (= scenario 3)
            (body.body-descriptor (& other) limits (http.HttpHeaderPublic))
            (body.body-descriptor (& chunked) limits (http.HttpHeaderPublic)))]
        (test.assert-true
          (not
            (body.body-matches-plan?
              (& descriptor)
              (if (= scenario 3)
                (& chunked)
                (& other))))
          "chunked declaration must match")
        (if (= scenario 0)
          (match (body.body-script-factory descriptor script 2)
            [(HttpBodyFactoryReady factory cap)
              (scripted-replay factory (factory-token cap))]
            [_ (io.panic "scripted factory rejected")])
          (close-script-attempt
            (ready (body.body-script descriptor script))
            scenario))))))

(define (work-limit-fixtures) : unit
  (let
    [unknown
      (http.HttpRequestPlanChunked
        (http.Http11ChunkedAuthorized)
        (http.header-name-set-empty))]
    [steps : (Array body.HttpBodyScriptStep 1)
      (array (body.HttpBodyScriptRun (cast 97 : u8) 3))]
    [terminal (body.HttpBodyProducerTrailers (http.headers-empty))]
    [out (scratch 5)]
    [limits (body.default-source-limits)]
    (set! limits.max-fill-bytes 1)
    (set! limits.max-bytes 1)
    (with
      ([live
          (ready
            (body.body-script
              (body.body-descriptor (& unknown) limits (http.HttpHeaderPublic))
              (body.HttpBodyScript
                (slice-view steps 0 1)
                (& terminal)
                (cast 0 : u16))))
          body.cleanup-body-source])
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillOk 1) unit]
        [_ (io.panic "byte cap first commit")])
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillErr (HttpBodyByteLimit) (HttpBodyClosed)) unit]
        [_ (io.panic "probe exceeded byte cap")]))
    (set! limits.max-fill-calls 1)
    (with
      ([live
          (ready
            (body.body-script
              (body.body-descriptor (& unknown) limits (http.HttpHeaderPublic))
              (body.HttpBodyScript
                (slice-view steps 0 1)
                (& terminal)
                (cast 0 : u16))))
          body.cleanup-body-source])
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillOk 1) unit]
        [_ (io.panic "fill cap first commit")])
      (match (fill (&mut live) (&mut out))
        [(HttpBodyFillErr (HttpBodyFillLimit) (HttpBodyClosed)) unit]
        [_ (io.panic "probe exceeded fill cap")])
      (test.assert-i64-eq
        (body.source-counts (& live)).fills
        1
        "exhaustion never dispatches"))
    (with
      ([live
          (ready
            (body.body-script
              (body.body-descriptor (& unknown) limits (http.HttpHeaderPublic))
              (body.HttpBodyScript
                (slice-view steps 0 1)
                (& terminal)
                (cast 0 : u16))))
          body.cleanup-body-source])
      (match (fill (&mut live) (&mut (scratch 0)))
        [(HttpBodyFillErr (HttpBodyInvalidScratch) (HttpBodyClosed)) unit]
        [_ (io.panic "zero scratch did not fail")])
      (test.assert-i64-eq
        (body.source-counts (& live)).fills
        0
        "invalid scratch never dispatches"))))

(define (main) : i64
  (empty-fixtures)
  (failed-fill-fixtures)
  (sensitive-eof-probe-fixture)
  (terminal-fixtures)
  (check-factory-errors)
  (check-factory-cleanup)
  (check-byte-replay)
  (large-script)
  (work-limit-fixtures)
  (script-trailer-fixtures)
  42)