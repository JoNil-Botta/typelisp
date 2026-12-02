(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_head_codec as head)
(import stdlib.net.http_trailer as trailer)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)
(import stdlib.test)

(define (body-limits [step : i64] [total : body.HttpBodyTotalLimit]) : body.HttpBodyDecodeLimits
  (body.HttpBodyDecodeLimits step total 0))

(define (decoder-ok [result : body.HttpBodyDecoderNewResult]) : body.HttpBodyDecoder
  (match result
    [(HttpBodyDecoderNewOk decoder) decoder]
    [(HttpBodyDecoderNewErr _) (io.panic "decoder initialization failed")]))

(define (completion-ok [decoder : body.HttpBodyDecoder]) : body.HttpBodyCompletion
  (match (body.body-decoder-into-completion decoder)
    [(HttpBodyCompletionOk completion) completion]
    [(HttpBodyCompletionUnavailable _) (io.panic "decoder not complete")]))

(define (plain-decoder [plan : http.HttpResponseBodyPlan] [step : i64]) : body.HttpBodyDecoder
  (decoder-ok
    (body.body-decoder-new
      plan
      (body.HttpBodyPlainTransport)
      (body-limits step (body.HttpBodyTotalUnlimited)))))

(define (prepare-trailers [declared : http.HttpHeaderNameSet]) : trailer.HttpResponseTrailerParser
  (let
    [approved : policy.HttpTrailerPolicy
      (match (policy.trailer-policy-add
        (policy.trailer-policy-empty)
        (http.HttpHeaderName (byte_buf.from-string "X-Check"))
        (http.HttpHeaderSensitive)
        (policy.HttpTrailerAtMostOnce))
        [(HttpTrailerPolicyAddOk result) result]
        [_ (io.panic "trailer policy setup failed")])]
    (match (trailer.response-trailer-parser-new
      (trailer.default-response-trailer-limits)
      approved
      declared)
      [(HttpResponseTrailerParserNewOk parser) parser]
      [_ (io.panic "trailer parser setup failed")])))

(define (chunked-decoder
  [limits : body.HttpBodyDecodeLimits]
  [chunk : body.HttpBodyChunkLimits]) : body.HttpBodyDecoder
  (decoder-ok
    (body.body-decoder-new-chunked
      (http.HttpResponsePlanChunked)
      (body.HttpBodyPlainTransport)
      limits
      chunk
      (prepare-trailers (http.header-name-set-empty)))))

(define (assert-bytes [actual : (& bytes)] [expected : String]) : unit
  (let
    [want : (& expected bytes) (byte_buf.str-as-bytes (& expected))]
    (test.assert-i64-eq
      (byte_buf.bytes-length actual)
      (byte_buf.bytes-length want)
      "byte length")
    (let
      [index : i64 0]
      (while (< index (byte_buf.bytes-length want))
        (test.assert-true
          (= (byte_buf.bytes-ref actual index) (byte_buf.bytes-ref want index))
          "byte value")
        (set! index (+ index 1))))))

(defstruct DriveResult
  (decoder body.HttpBodyDecoder)
  (data byte_buf.ByteBuf)
  (consumed i64))

; A set bit after byte i ends a feed there.
(define (drive-layout
  [decoder : body.HttpBodyDecoder]
  [wire : (& wire bytes)]
  [boundary : i64]
  [mask : i64]) : DriveResult
  (let
    [next : body.HttpBodyDecoder decoder]
    [data : byte_buf.ByteBuf (byte_buf.new)]
    [length : i64 (byte_buf.bytes-length wire)]
    [offset : i64 0]
    [stop : bool false]
    (while (and (not stop) (< offset length))
      (let
        [end : i64
          (cond
            [(>= mask 0)
              (let
                [end : i64 (+ offset 1)]
                (while (and
                  (< end length)
                  (= (bit-and mask (shl 1 (- end 1))) 0))
                  (set! end (+ end 1)))
                end)]
            [(< boundary 0) (+ offset 1)]
            [(< offset boundary) boundary]
            [else length])]
        [result : (body.HttpBodyFeed wire)
          (body.body-decoder-feed
            next
            (byte_buf.bytes-slice-view wire offset (- end offset)))]
        (set! offset (+ offset result.consumed))
        (match result.step
          [(HttpBodyData data-step)
            (let
              [view (body.body-data-view (& data-step))]
              (test.assert-true
                (> (byte_buf.bytes-length view) 0)
                "nonempty borrowed view")
              (set! data (byte_buf.append-bytes data view)))
            (set! next (body.body-data-resume data-step))]
          [(HttpBodyNeedInput resumed)
            (test.assert-i64-eq end offset "NeedInput consumes available bytes")
            (set! next resumed)]
          [(HttpBodyComplete resumed)
            (set! next resumed)
            (set! stop true)]
          [(HttpBodyError resumed _)
            (set! next resumed)
            (set! stop true)])))
    (DriveResult next data offset)))

(define (drive
  [decoder : body.HttpBodyDecoder]
  [wire : (& wire bytes)]
  [boundary : i64]) : DriveResult
  (drive-layout decoder wire boundary -1))

(define (assert-complete
  [run : DriveResult]
  [wire : (& wire bytes)]
  [decoded : String]
  [suffix : String]
  [expected-trailers : i64]
  [must-close : bool]) : unit
  (assert-bytes (byte_buf.as-bytes (& run.data)) decoded)
  (assert-bytes
    (byte_buf.bytes-slice-view
      wire
      run.consumed
      (- (byte_buf.bytes-length wire) run.consumed))
    suffix)
  (let
    [completion : body.HttpBodyCompletion (completion-ok run.decoder)]
    (test.assert-i64-eq completion.wire-consumed run.consumed "wire total")
    (test.assert-i64-eq
      completion.decoded
      (byte_buf.len (& run.data))
      "decoded total")
    (test.assert-bool-eq
      (match completion.kind
        [(HttpBodyMustClose) true]
        [_ false])
      must-close
      "completion kind")
    (test.assert-i64-eq
      (http.headers-len (& completion.trailers))
      expected-trailers
      "trailer count")
    (when
      (> expected-trailers 0)
      (let
        [field : (& completion http.HttpHeaderField)
          (http.headers-ref (& completion.trailers) 0)]
        (assert-bytes (byte_buf.as-bytes (& field.name.bytes)) "x-Check")
        (assert-bytes (byte_buf.as-bytes (& field.value.bytes)) "approved")
        (test.assert-true
          (match (http.header-field-sensitivity field)
            [(HttpHeaderSensitive) true]
            [_ false])
          "trailer sensitivity")))))

(define (assert-base-partitions) : unit
  (let
    [input : String "abcdefghTAIL"]
    [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
    [split : i64 -1]
    (while (<= split (byte_buf.bytes-length wire))
      (assert-complete
        (drive (plain-decoder (http.HttpResponsePlanNone) 2) wire split)
        wire
        ""
        "abcdefghTAIL"
        0
        false)
      (assert-complete
        (drive (plain-decoder (http.HttpResponsePlanFixed 0) 2) wire split)
        wire
        ""
        "abcdefghTAIL"
        0
        false)
      (assert-complete
        (drive (plain-decoder (http.HttpResponsePlanFixed 1) 2) wire split)
        wire
        "a"
        "bcdefghTAIL"
        0
        false)
      (assert-complete
        (drive (plain-decoder (http.HttpResponsePlanFixed 8) 2) wire split)
        wire
        "abcdefgh"
        "TAIL"
        0
        false)
      (let
        [run : DriveResult
          (drive
            (plain-decoder (http.HttpResponsePlanCloseDelimited) 2)
            wire
            split)]
        (match (body.body-decoder-finish run.decoder (body.HttpBodyOrderlyEof))
          [(HttpBodyFinishComplete done)
            (assert-complete
              (DriveResult done run.data run.consumed)
              wire
              "abcdefghTAIL"
              ""
              0
              true)]
          [_ (io.panic "plain close must finish")]))
      (set! split (+ split 1)))))

(define (assert-chunk-partitions) : unit
  (let
    [input : String
      "003 \t; plain ; token = yes;x=\"q\\\"uote\";empty=\"\"\r\nabc\r\nA\r\n0123456789\r\n00;zero\r\nx-Check: approved\r\n\r\nTAIL"]
    [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
    [split : i64 -1]
    (while (<= split (byte_buf.bytes-length wire))
      (let
        [run : DriveResult
          (drive
            (chunked-decoder
              (body-limits 2 (body.HttpBodyTotalAtMost 13))
              (body.default-body-chunk-limits))
            wire
            split)]
        (match (body.body-decoder-finish
          run.decoder
          (body.HttpBodyTlsIncompleteClose))
          [(HttpBodyFinishComplete done)
            (assert-complete
              (DriveResult done run.data run.consumed)
              wire
              "abc0123456789"
              "TAIL"
              1
              false)]
          [_ (io.panic "chunked response must already be complete")]))
      (set! split (+ split 1)))))

(define (assert-head-plan
  [input : String]
  [method : http.HttpResponseRequestMethod]
  [connect : http.HttpConnectCapability]
  [decoded : String]
  [suffix : String]
  [trailers : i64]) : unit
  (let
    [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
    [parser : head.HttpResponseParser
      (match (head.response-parser-new
        (http.default-head-limits)
        method
        connect)
        [(HttpResponseParserNewOk parser) parser]
        [_ (io.panic "head parser setup failed")])]
    (match (head.response-parser-feed parser wire)
      [(HttpResponseFeedComplete response consumed)
        (let
          [decoder : body.HttpBodyDecoder
            (match response.body-plan
              [(HttpResponsePlanChunked)
                (decoder-ok
                  (body.body-decoder-new-chunked
                    response.body-plan
                    (body.HttpBodyPlainTransport)
                    (body.default-body-decode-limits)
                    (body.default-body-chunk-limits)
                    (prepare-trailers response.trailer-names)))]
              [_ (plain-decoder response.body-plan 32)])]
          [data : (& input bytes)
            (byte_buf.bytes-slice-view
              wire
              consumed
              (- (byte_buf.bytes-length wire) consumed))]
          (assert-complete
            (drive decoder data 0)
            data
            decoded
            suffix
            trailers
            false))]
      [_ (io.panic "response head parse failed")])))

(define (assert-head-plans) : unit
  (assert-head-plan
    "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nTAIL"
    (http.HttpResponseToHead)
    (http.HttpConnectDenied)
    ""
    "TAIL"
    0)
  (assert-head-plan
    "HTTP/1.1 103 Early Hints\r\n\r\nTAIL"
    (http.HttpResponseToOther)
    (http.HttpConnectDenied)
    ""
    "TAIL"
    0)
  (assert-head-plan
    "HTTP/1.1 204 No Content\r\n\r\nTAIL"
    (http.HttpResponseToOther)
    (http.HttpConnectDenied)
    ""
    "TAIL"
    0)
  (assert-head-plan
    "HTTP/1.1 304 Not Modified\r\n\r\nTAIL"
    (http.HttpResponseToOther)
    (http.HttpConnectDenied)
    ""
    "TAIL"
    0)
  (assert-head-plan
    "HTTP/1.1 200 OK\r\n\r\nTUNNEL"
    (http.HttpResponseToConnect)
    (http.HttpConnectAuthorized)
    ""
    "TUNNEL"
    0)
  (assert-head-plan
    "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\naTAIL"
    (http.HttpResponseToOther)
    (http.HttpConnectDenied)
    "a"
    "TAIL"
    0)
  (assert-head-plan
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: X-Check\r\n\r\n0\r\nx-Check: approved\r\n\r\nTAIL"
    (http.HttpResponseToOther)
    (http.HttpConnectDenied)
    ""
    "TAIL"
    1))

(define (signal-at [index : i64]) : body.HttpBodyTerminalSignal
  (cond
    [(= index 0) (body.HttpBodyOrderlyEof)]
    [(= index 1) (body.HttpBodyTlsCloseNotify)]
    [(= index 2) (body.HttpBodyTlsIncompleteClose)]
    [(= index 3) (body.HttpBodyTlsAlert)]
    [(= index 4) (body.HttpBodyReset)]
    [(= index 5) (body.HttpBodyTimeout)]
    [(= index 6) (body.HttpBodyCancelled)]
    [else (body.HttpBodyIoFailure)]))

(define (assert-finish
  [decoder : body.HttpBodyDecoder]
  [signal : body.HttpBodyTerminalSignal]
  [succeeds : bool]
  [valid-signal : bool]) : unit
  (match (body.body-decoder-finish decoder signal)
    [(HttpBodyFinishComplete done)
      (test.assert-true succeeds "terminal success")
      (completion-ok done)
      unit]
    [(HttpBodyFinishErr failed failure)
      (test.assert-false succeeds "terminal failure")
      (test.assert-true
        (match failure.kind
          [(HttpBodyIncomplete _) valid-signal]
          [(HttpBodyInvalidTerminalSignal _) (not valid-signal)]
          [_ false])
        "terminal category")
      (test.assert-true
        (match (body.body-decoder-disposition (& failed))
          [(HttpBodyPoisonedIncomplete _) true]
          [_ false])
        "poisoned disposition")]))

(define (assert-transport [transport : body.HttpBodyTransport] [tls : bool]) : unit
  (let
    [index : i64 0]
    [limits : body.HttpBodyDecodeLimits (body.default-body-decode-limits)]
    [input : String "qTAIL"]
    [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
    (while (< index 8)
      (let
        [valid : bool
          (if tls
            (!= index 0)
            (or (= index 0) (>= index 4)))]
        (assert-finish
          (decoder-ok
            (body.body-decoder-new
              (http.HttpResponsePlanCloseDelimited)
              transport
              limits))
          (signal-at index)
          (if tls
            (= index 1)
            (= index 0))
          valid)
        (assert-finish
          (decoder-ok
            (body.body-decoder-new
              (http.HttpResponsePlanFixed 2)
              transport
              limits))
          (signal-at index)
          false
          valid)
        (assert-finish
          (decoder-ok
            (body.body-decoder-new (http.HttpResponsePlanNone) transport limits))
          (signal-at index)
          true
          valid)
        (let
          [decoder : body.HttpBodyDecoder
            (decoder-ok
              (body.body-decoder-new
                (http.HttpResponsePlanFixed 1)
                transport
                limits))]
          [fed : (body.HttpBodyFeed input)
            (body.body-decoder-feed decoder wire)]
          (test.assert-i64-eq fed.consumed 1 "final fixed data consumed")
          (match fed.step
            [(HttpBodyData data-step)
              (assert-bytes (body.body-data-view (& data-step)) "q")
              (let
                [complete : body.HttpBodyDecoder
                  (body.body-data-resume data-step)]
                (test.assert-true
                  (match (body.body-decoder-disposition (& complete))
                    [(HttpBodyReuseEligibleComplete) true]
                    [_ false])
                  "final data is complete")
                (assert-finish complete (signal-at index) true valid))]
            [_ (io.panic "fixed should expose final data")])))
      (set! index (+ index 1)))))

(define (assert-trailer-eof-detail
  [failure : (& body.HttpBodyDecodeError)]
  [end : i64]
  [offset : i64]
  [start : i64]
  [bare-cr : bool]) : unit
  (test.assert-i64-eq failure.wire-consumed end "EOF consumes no wire bytes")
  (test.assert-i64-eq failure.offset offset "body-relative trailer diagnostic")
  (match failure.kind
    [(HttpBodyTrailerFailure error)
      (test.assert-i64-eq
        error.offset
        (- offset start)
        "trailer-relative diagnostic")
      (test.assert-true
        (match error.kind
          [(HttpResponseTrailerFieldError (HttpBareCarriageReturn)) bare-cr]
          [(or (HttpResponseTrailerTruncatedField)
               (HttpResponseTrailerTruncatedTerminator))
            (not bare-cr)]
          [_ false])
        "trailer EOF category")]
    [_ (io.panic "expected trailer EOF diagnostic")]))

(define (assert-chunk-terminals) : unit
  (let
    [input : String "2;x=\"q\\\"z\"\r\nab\r\n0\r\nx-Check: approved\r\n\r\n"]
    [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
    [length : i64 (byte_buf.bytes-length wire)]
    [trailer-start : i64 (- length (string-length "x-Check: approved\r\n\r\n"))]
    [end : i64 0]
    (while (<= end length)
      (let
        [signal : i64 0]
        (while (< signal 8)
          (let
            [run : DriveResult
              (drive
                (chunked-decoder
                  (body.default-body-decode-limits)
                  (body.default-body-chunk-limits))
                (byte_buf.bytes-slice-view wire 0 end)
                -1)]
            (test.assert-i64-eq run.consumed end "prefix consumed exactly")
            (if (and (= signal 0) (>= end trailer-start) (< end length))
              (let
                [bare-cr : bool
                  (and
                    (> end trailer-start)
                    (= (byte_buf.bytes-ref wire (- end 1)) 13))]
                [offset : i64
                  (if bare-cr
                    (- end 1)
                    end)]
                (match (body.body-decoder-finish run.decoder (signal-at signal))
                  [(HttpBodyFinishErr failed failure)
                    (assert-trailer-eof-detail
                      (& failure)
                      end
                      offset
                      trailer-start
                      bare-cr)
                    (match (body.body-decoder-finish
                      failed
                      (body.HttpBodyTimeout))
                      [(HttpBodyFinishErr _ repeated)
                        (assert-trailer-eof-detail
                          (& repeated)
                          end
                          offset
                          trailer-start
                          bare-cr)]
                      [_ (io.panic "trailer failure must be sticky")])]
                  [_ (io.panic "expected incomplete trailers")]))
              (assert-finish
                run.decoder
                (signal-at signal)
                (= end length)
                (or (= signal 0) (>= signal 4)))))
          (set! signal (+ signal 1))))
      (set! end (+ end 1)))))

(define (failure-code [failure : (& body.HttpBodyDecodeError)]) : i64
  (match failure.kind
    [(HttpBodyInvalidChunkSize) 1]
    [(HttpBodyChunkSizeOverflow) 2]
    [(HttpBodyChunkDigitsExceeded) 3]
    [(HttpBodyChunkSizeLineExceeded) 4]
    [(HttpBodyInvalidChunkExtension) 5]
    [(HttpBodyChunkExtensionExceeded) 6]
    [(HttpBodyTotalExtensionExceeded) 7]
    [(HttpBodyTooManyChunks) 8]
    [(HttpBodyInvalidChunkTerminator) 9]
    [(HttpBodyTrailerFailure trailer-error)
      (match trailer-error.kind
        [(HttpResponseTrailerFieldError _) 10]
        [(HttpResponseTrailerPolicyError _) 11]
        [_ 12])]
    [(HttpBodyTotalExceeded) 13]
    [(HttpBodyInvalidLimits) 14]
    [(HttpBodyFixedLengthExceedsTotal) 15]
    [(HttpBodyUnsupportedTransferCoding _) 16]
    [(HttpBodyChunkedRequiresTrailerParser) 17]
    [(HttpBodyInvalidFixedLength) 18]
    [(HttpBodyTrailerParserNotFresh) 19]
    [(HttpBodyUnexpectedChunkPlan) 20]
    [_ 0]))

(define (assert-chunk-failure
  [input : String]
  [code : i64]
  [offset : i64]
  [consumed : i64]
  [decoded : i64]
  [limits : body.HttpBodyDecodeLimits]
  [chunk : body.HttpBodyChunkLimits]) : unit
  (let
    [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
    [split : i64 -1]
    (while (<= split (byte_buf.bytes-length wire))
      (let
        [run : DriveResult (drive (chunked-decoder limits chunk) wire split)]
        (test.assert-i64-eq run.consumed consumed "failed prefix")
        (test.assert-i64-eq
          (byte_buf.len (& run.data))
          decoded
          "data exposed before failure")
        (match (body.body-decoder-disposition (& run.decoder))
          [(HttpBodyPoisonedIncomplete failure)
            (test.assert-i64-eq (failure-code failure) code "error category")
            (test.assert-i64-eq failure.offset offset "error offset")
            (test.assert-i64-eq
              failure.wire-consumed
              consumed
              "failed wire total")
            (test.assert-i64-eq failure.decoded decoded "failed decoded total")]
          [_ (io.panic "expected poisoned chunk disposition")])
        (let
          [again : (body.HttpBodyFeed input)
            (body.body-decoder-feed run.decoder wire)]
          (test.assert-i64-eq again.consumed 0 "failed re-feed consumes zero")
          (match again.step
            [(HttpBodyError failed failure)
              (test.assert-i64-eq
                (failure-code (& failure))
                code
                "stable re-feed error")
              (match (body.body-decoder-finish failed (body.HttpBodyTimeout))
                [(HttpBodyFinishErr _ repeated)
                  (test.assert-i64-eq
                    (failure-code (& repeated))
                    code
                    "stable terminal error")]
                [_ (io.panic "failed decoder cannot complete")])]
            [_ (io.panic "expected failed re-feed")])))
      (set! split (+ split 1)))))

(define (assert-chunk-failures) : unit
  (let
    [limits : body.HttpBodyDecodeLimits (body.default-body-decode-limits)]
    [chunk : body.HttpBodyChunkLimits (body.default-body-chunk-limits)]
    (assert-chunk-failure "\r\nSUFFIX" 1 0 1 0 limits chunk)
    (assert-chunk-failure "+1\r\nSUFFIX" 1 0 1 0 limits chunk)
    (assert-chunk-failure "-1\r\nSUFFIX" 1 0 1 0 limits chunk)
    (assert-chunk-failure "0x1\r\nSUFFIX" 1 1 2 0 limits chunk)
    (assert-chunk-failure "g\r\nSUFFIX" 1 0 1 0 limits chunk)
    (assert-chunk-failure "8000000000000000\r\nSUFFIX" 2 15 16 0 limits chunk)
    (assert-chunk-failure
      "000\r\nSUFFIX"
      3
      2
      3
      0
      limits
      (body.HttpBodyChunkLimits 2 20 17 20 10))
    (assert-chunk-failure
      "00;x\r\nSUFFIX"
      4
      5
      6
      0
      limits
      (body.HttpBodyChunkLimits 2 5 2 20 10))
    (assert-chunk-failure "0 \r\nSUFFIX" 5 2 3 0 limits chunk)
    (assert-chunk-failure "0;\r\nSUFFIX" 5 2 3 0 limits chunk)
    (assert-chunk-failure "0;x \r\nSUFFIX" 5 4 5 0 limits chunk)
    (assert-chunk-failure "0;x=\r\nSUFFIX" 5 4 5 0 limits chunk)
    (assert-chunk-failure "0;x=\"q\r\nSUFFIX" 5 6 7 0 limits chunk)
    (assert-chunk-failure "0;x=\"q\\\r\nSUFFIX" 5 7 8 0 limits chunk)
    (assert-chunk-failure "0;x=\"\"z\r\nSUFFIX" 5 6 7 0 limits chunk)
    (assert-chunk-failure "0;x=yes \r\nSUFFIX" 5 8 9 0 limits chunk)
    (assert-chunk-failure
      "0;x\r\nSUFFIX"
      6
      2
      3
      0
      limits
      (body.HttpBodyChunkLimits 2 20 1 20 10))
    (assert-chunk-failure
      "1;x\r\na\r\n0;y\r\nSUFFIX"
      7
      10
      11
      1
      limits
      (body.HttpBodyChunkLimits 2 20 4 3 10))
    (assert-chunk-failure
      "1\r\na\r\n1\r\nb\r\nSUFFIX"
      8
      8
      9
      1
      limits
      (body.HttpBodyChunkLimits 2 20 4 4 1))
    (assert-chunk-failure "1\rXa\r\nSUFFIX" 9 2 3 0 limits chunk)
    (assert-chunk-failure "1\r\naX\nSUFFIX" 9 4 5 1 limits chunk)
    (assert-chunk-failure "1\r\na\rXSUFFIX" 9 5 6 1 limits chunk)
    (assert-chunk-failure "0\r\n\nSUFFIX" 10 3 4 0 limits chunk)
    (assert-chunk-failure
      "0\r\nContent-Length: 1\r\n\r\nSUFFIX"
      11
      3
      22
      0
      limits
      chunk)
    (assert-chunk-failure
      "3\r\nabc\r\nSUFFIX"
      13
      2
      3
      0
      (body-limits 1 (body.HttpBodyTotalAtMost 2))
      chunk)
    (assert-chunk-failure
      "1\r\na\r\n2\r\nbc\r\nSUFFIX"
      13
      8
      9
      1
      (body-limits 1 (body.HttpBodyTotalAtMost 2))
      chunk)))

(define (assert-init-error
  [result : body.HttpBodyDecoderNewResult]
  [code : i64]) : unit
  (match result
    [(HttpBodyDecoderNewErr failure)
      (test.assert-i64-eq (failure-code (& failure)) code "init category")
      (test.assert-i64-eq failure.wire-consumed 0 "init wire count")
      (test.assert-i64-eq failure.decoded 0 "init decoded count")]
    [_ (io.panic "expected initialization failure")]))

(define (assert-stale-trailer-parser) : unit
  (let
    [prefix : String "x"]
    [parser : trailer.HttpResponseTrailerParser
      (prepare-trailers (http.header-name-set-empty))]
    (match (trailer.response-trailer-parser-feed
      parser
      (byte_buf.str-as-bytes (& prefix)))
      [(HttpResponseTrailerFeedNeedInput used _)
        (assert-init-error
          (body.body-decoder-new-chunked
            (http.HttpResponsePlanChunked)
            (body.HttpBodyPlainTransport)
            (body.default-body-decode-limits)
            (body.default-body-chunk-limits)
            used)
          19)]
      [_ (io.panic "expected open trailer parser with consumed input")])))

(define (assert-inits-and-close-limit) : unit
  (let
    [plain : body.HttpBodyTransport (body.HttpBodyPlainTransport)]
    [none : http.HttpResponseBodyPlan (http.HttpResponsePlanNone)]
    [close : http.HttpResponseBodyPlan (http.HttpResponsePlanCloseDelimited)]
    [chunk : http.HttpResponseBodyPlan (http.HttpResponsePlanChunked)]
    [defaults : body.HttpBodyDecodeLimits (body.default-body-decode-limits)]
    [cap : body.HttpBodyDecodeLimits
      (body-limits 2 (body.HttpBodyTotalAtMost 2))]
    (assert-init-error
      (body.body-decoder-new
        none
        plain
        (body-limits 0 (body.HttpBodyTotalUnlimited)))
      14)
    (assert-init-error
      (body.body-decoder-new
        none
        plain
        (body-limits 1 (body.HttpBodyTotalAtMost -1)))
      14)
    (assert-init-error
      (body.body-decoder-new
        none
        plain
        (body.HttpBodyDecodeLimits 1 (body.HttpBodyTotalUnlimited) -1))
      14)
    (assert-init-error
      (body.body-decoder-new (http.HttpResponsePlanFixed 3) plain cap)
      15)
    (assert-init-error
      (body.body-decoder-new (http.HttpResponsePlanFixed -1) plain cap)
      18)
    (assert-init-error
      (body.body-decoder-new
        (http.HttpResponsePlanUnsupportedTransferCoding (http.HttpWireChunked))
        plain
        defaults)
      16)
    (assert-init-error (body.body-decoder-new chunk plain defaults) 17)
    (assert-init-error
      (body.body-decoder-new-chunked
        chunk
        plain
        defaults
        (body.HttpBodyChunkLimits 0 20 17 20 10)
        (prepare-trailers (http.header-name-set-empty)))
      14)
    (assert-init-error
      (body.body-decoder-new-chunked
        none
        plain
        defaults
        (body.default-body-chunk-limits)
        (prepare-trailers (http.header-name-set-empty)))
      20)
    (let
      [input : String "abX"]
      [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
      [decoder : body.HttpBodyDecoder
        (decoder-ok (body.body-decoder-new close plain cap))]
      [over : (body.HttpBodyFeed input) (body.body-decoder-feed decoder wire)]
      (test.assert-i64-eq over.consumed 0 "atomic over-cap feed")
      (match over.step
        [(HttpBodyError _ failure)
          (test.assert-i64-eq failure.decoded 0 "atomic over-cap decoded count")
          (test.assert-i64-eq
            (failure-code (& failure))
            13
            "atomic over-cap cause")]
        [_ (io.panic "over-cap close feed must fail")])
      (let
        [exact : (body.HttpBodyFeed input)
          (body.body-decoder-feed
            (decoder-ok (body.body-decoder-new close plain cap))
            (byte_buf.bytes-slice-view wire 0 2))]
        (match exact.step
          [(HttpBodyData data-step)
            (assert-bytes (body.body-data-view (& data-step)) "ab")
            (let
              [over : (body.HttpBodyFeed input)
                (body.body-decoder-feed
                  (body.body-data-resume data-step)
                  (byte_buf.bytes-slice-view wire 2 1))]
              (test.assert-i64-eq over.consumed 0 "atomic after exact cap")
              (match over.step
                [(HttpBodyError _ failure)
                  (test.assert-i64-eq
                    failure.decoded
                    2
                    "previous view stays delivered")
                  (test.assert-i64-eq
                    (failure-code (& failure))
                    13
                    "additional byte cause")]
                [_ (io.panic "extra byte at cap must fail")]))]
          [_ (io.panic "exact cap should produce data")]))
      (let
        [run : DriveResult
          (drive
            (decoder-ok (body.body-decoder-new close plain cap))
            (byte_buf.bytes-slice-view wire 0 2)
            -1)]
        (assert-finish run.decoder (body.HttpBodyOrderlyEof) true true)))))

(define (assert-all-short-partitions) : unit
  (let
    [input : String "1\r\na\r\n0\r\n\r\nT"]
    [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
    [mask : i64 0]
    [partitions : i64 (shl 1 (- (byte_buf.bytes-length wire) 1))]
    (while (< mask partitions)
      (assert-complete
        (drive-layout
          (chunked-decoder
            (body-limits 1 (body.HttpBodyTotalAtMost 1))
            (body.default-body-chunk-limits))
          wire
          0
          mask)
        wire
        "a"
        "T"
        0
        false)
      (set! mask (+ mask 1))))
  (let
    [input : String "abT"]
    [wire : (& input bytes) (byte_buf.str-as-bytes (& input))]
    [mask : i64 0]
    (while (< mask 4)
      (assert-complete
        (drive-layout (plain-decoder (http.HttpResponsePlanNone) 1) wire 0 mask)
        wire
        ""
        "abT"
        0
        false)
      (assert-complete
        (drive-layout
          (plain-decoder (http.HttpResponsePlanFixed 2) 1)
          wire
          0
          mask)
        wire
        "ab"
        "T"
        0
        false)
      (let
        [run : DriveResult
          (drive-layout
            (plain-decoder (http.HttpResponsePlanCloseDelimited) 1)
            wire
            0
            mask)]
        (match (body.body-decoder-finish run.decoder (body.HttpBodyOrderlyEof))
          [(HttpBodyFinishComplete done)
            (assert-complete
              (DriveResult done run.data run.consumed)
              wire
              "abT"
              ""
              0
              true)]
          [_ (io.panic "close body must complete")]))
      (set! mask (+ mask 1)))))

(define (main) : i64
  (assert-base-partitions)
  (assert-all-short-partitions)
  (assert-chunk-partitions)
  (assert-head-plans)
  (assert-transport (body.HttpBodyPlainTransport) false)
  (assert-transport (body.HttpBodyTlsTransport) true)
  (assert-chunk-terminals)
  (assert-chunk-failures)
  (assert-inits-and-close-limit)
  (assert-stale-trailer-parser)
  42)