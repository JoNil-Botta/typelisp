;# One outstanding HTTP/1.1 request over a caller-supplied duplex transport.
;#
;# From a checkout, use `--stdlib-root stdlib` to resolve this module and
;# its codec dependencies. Installed-compiler packaging is tracked in #10405.
;#
;# Wrap a connected transport with exchange-adapter and move it to exchange-open.
;# Pass the connection to exchange-start with an origin-form request and no
;# request body. Content-Length
;# zero is allowed. Fixed and chunked uploads, Expect, CONNECT, and switching
;# protocols are unsupported. The strict head codec rejects HTTP/1.0.
;#
;# Each exchange-head-step or exchange-body-step makes at most one bounded
;# transport call. On WouldBlock, schedule the next step when the indicated
;# direction is ready. The driver owns waiting, deadlines and cancellation:
;# pass HttpExchangeTimeout or HttpExchangeCancel on interruption even if the
;# adapter is still blocked. HttpExchangeAdvance can be driven immediately.
;# Informational steps expose the checked head and retain any coalesced bytes.
;#
;# Keep each returned owner for the next step or use its cleanup function to
;# abandon it. HttpExchangeResponse returns an owner of the checked final head,
;# body and connection. Borrow the head with exchange-response-head.
;# Body data is copied into caller storage and the returned count
;# gives the live prefix. An open body with empty output returns
;# HttpExchangeOutput. Drive through HttpExchangeBodyComplete to obtain the final
;# head, trailers and any reusable connection. Dropping an owner via its cleanup
;# closes the transport. A completed response with a buffered suffix closes as poisoned;
;# the error retains those exact bytes for explicit inspection.
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.net.http_types as http)
(import stdlib.net.http_head_codec as head)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_trailer as trailer)
(import stdlib.net.http_trailer_policy as policy)

;: A terminal or WouldBlock transfers zero bytes. Progress must be positive
;: and no larger than the offered view, for both reads and writes.
(defenum HttpExchangeIo
  (HttpExchangeProgress i64)
  (HttpExchangeWouldBlock)
  (HttpExchangeTerminal body.HttpBodyTerminalSignal))

;: Bind the close callback to its transport context.
(defstruct HttpExchangeClose
  (context i64 (:opaque))
  (callback (-> i64 unit) (:opaque)))

;: Release a transport using its registered callback.
(define (close-transport [handle : HttpExchangeClose]) : unit
  (handle.callback handle.context))

;: Move-only owner of a connected transport.
(defstruct HttpExchangeAdapter
  (:cleanup close-adapter)
  (handle HttpExchangeClose (:opaque) (:cleanup close-transport))
  (read (-> i64 (&mut buffer bytes) HttpExchangeIo) (:opaque))
  (write (-> i64 (& buffer bytes) HttpExchangeIo) (:opaque))
  (transport body.HttpBodyTransport (:opaque)))

;: Adopt an exclusively owned context once. Callbacks are finite and retain no
;: buffer borrows. Close consumes the transport even if the underlying close fails.
(define (exchange-adapter
  [context : i64]
  [read : (-> i64 (&mut buffer bytes) HttpExchangeIo)]
  [write : (-> i64 (& buffer bytes) HttpExchangeIo)]
  [close : (-> i64 unit)]
  [transport : body.HttpBodyTransport]) : HttpExchangeAdapter
  (HttpExchangeAdapter (HttpExchangeClose context close) read write transport))

;: Exclusive idle transport, either newly opened or returned by completion.
(defstruct HttpExchangeConnection
  (:cleanup exchange-close)
  (adapter HttpExchangeAdapter (:opaque) (:owned)))

;: Bound each transport operation, the number of informational heads, and each response framing stage.
(defstruct HttpExchangeLimits
  (io-bytes i64)
  (max-informational i64)
  (head http.HttpHeadLimits)
  (body body.HttpBodyDecodeLimits)
  (chunk body.HttpBodyChunkLimits)
  (trailer trailer.HttpResponseTrailerLimits))

;: Use 16 KiB I/O operations, up to eight informational responses, and the default codec limits.
(define (default-exchange-limits) : HttpExchangeLimits
  (HttpExchangeLimits
    16384
    8
    (http.default-head-limits)
    (body.default-body-decode-limits)
    (body.default-body-chunk-limits)
    (trailer.default-response-trailer-limits)))

;: The caller supplies cancellation or deadline expiry when driving the next step.
(defenum HttpExchangeControl
  (HttpExchangeContinue)
  (HttpExchangeCancel)
  (HttpExchangeTimeout))

;: Advance immediately, wait for the requested transport direction, or supply output space.
(defenum HttpExchangeInterest
  (HttpExchangeAdvance)
  (HttpExchangeReadable)
  (HttpExchangeWritable)
  (HttpExchangeOutput))

;: Identify the request or response stage that recorded an exchange error.
(defenum HttpExchangePhase
  (HttpExchangeRequestHead)
  (HttpExchangeResponseHead)
  (HttpExchangeResponseBody))

;: Count accepted request wire bytes and consumed response wire bytes separately for heads and bodies.
(defstruct HttpExchangeCounts
  (request-head-accepted i64)
  (request-body-accepted i64)
  (response-head-consumed i64)
  (response-body-consumed i64))

;: Evidence for a higher-level replay decision. Invalid write counts make
;: request visibility uncertain even when no accepted bytes can be recorded.
(defenum HttpExchangeRetryEvidence
  (HttpExchangeNoBytesObserved)
  (HttpExchangeBytesMayBeObserved))

;: Fixed-capacity receive storage, configured from 1 to 65536 bytes.
;: Refill only when [start, end) is empty.
(defstruct HttpExchangeReceive
  (storage byte_buf.ByteBuf (:opaque))
  (start i64 (:opaque))
  (end i64 (:opaque)))

;: Identify a transport, framing, or state failure after an exchange starts.
(defenum HttpExchangeFailure
  (HttpExchangeTransport body.HttpBodyTerminalSignal)
  (HttpExchangeInvalidIoCount i64 i64)
  (HttpExchangeHeadError http.HttpHeadError)
  (HttpExchangeBodyError body.HttpBodyDecodeError)
  (HttpExchangeTrailerError trailer.HttpResponseTrailerError)
  (HttpExchangeTooManyInformational)
  (HttpExchangeSwitchingProtocols)
  (HttpExchangeInvalidCodecProgress)
  (HttpExchangeBodyCapExceeded)
  (HttpExchangeUnexpectedSuffix HttpExchangeReceive))

;: Every exchange failure consumes and closes the poisoned connection.
(defstruct HttpExchangeError
  (phase HttpExchangePhase)
  (cause HttpExchangeFailure)
  (counts HttpExchangeCounts)
  (retry-evidence HttpExchangeRetryEvidence))

;: Explain why request setup returned the idle connection to the caller.
(defenum HttpExchangeRejection
  (HttpExchangeInvalidLimits)
  (HttpExchangeInvalidRequest http.HttpHeadError)
  (HttpExchangeUnsupportedExpect)
  (HttpExchangeUnsupportedUpgrade)
  (HttpExchangeUnsupportedConnect))

;: Track pending request bytes or the parser for the next response head.
(defenum HttpExchangeHeadState
  (HttpExchangeSending byte_buf.ByteBuf)
  (HttpExchangeReceiving head.HttpResponseParser)
  (ExchangeDispatchingHead))

;: Own the connection, receive storage, and framing state until a final head arrives.
(defstruct HttpExchangeHeadCursor
  (:cleanup close-head-cursor)
  (connection HttpExchangeConnection (:opaque) (:owned))
  (state HttpExchangeHeadState (:opaque))
  (receive HttpExchangeReceive (:opaque))
  (limits HttpExchangeLimits (:opaque))
  (method http.HttpResponseRequestMethod (:opaque))
  (trailer-policy policy.HttpTrailerPolicy (:opaque))
  (close-requested bool (:opaque))
  (informational i64 (:opaque))
  (counts HttpExchangeCounts (:opaque)))

;: Move this handle into the next head step. Abandoning it closes the connection.
(defstruct HttpExchangePending
  (:cleanup exchange-abandon-head)
  (cursor HttpExchangeHeadCursor (:opaque) (:owned)))

;: Own the checked final head, buffered input and decoder until completion or failure.
(defstruct HttpExchangeBodyCursor
  (:cleanup close-body-cursor)
  (connection HttpExchangeConnection (:opaque) (:owned))
  (head http.HttpResponseHead (:opaque))
  (decoder body.HttpBodyDecoder (:opaque))
  (receive HttpExchangeReceive (:opaque))
  (close-requested bool (:opaque))
  (counts HttpExchangeCounts (:opaque)))

;: The checked final head and its body. Move the owner into each body step.
(defstruct HttpExchangeBody
  (:cleanup exchange-abandon-body)
  (cursor HttpExchangeBodyCursor (:opaque) (:owned)))

;: Borrow the final checked head before or during body streaming.
(define (exchange-response-head [response : (& HttpExchangeBody)]) : (&
    http.HttpResponseHead)
  (& response.cursor.head))

;: Progress and the decoder's authoritative remaining-length information.
(defstruct HttpExchangeBodySnapshot
  (counts HttpExchangeCounts)
  (decoded i64)
  (remaining body.HttpBodyRemaining))

;: Inspect a body without advancing the exchange or calling the transport.
(define (exchange-body-snapshot [stream : (& HttpExchangeBody)]) : HttpExchangeBodySnapshot
  (HttpExchangeBodySnapshot
    (HttpExchangeCounts
      stream.cursor.counts.request-head-accepted
      stream.cursor.counts.request-body-accepted
      stream.cursor.counts.response-head-consumed
      stream.cursor.counts.response-body-consumed)
    (body.body-decoder-decoded (& stream.cursor.decoder))
    (body.body-decoder-remaining (& stream.cursor.decoder))))

;: Return an active exchange or a setup error with the original idle connection.
(defenum HttpExchangeStart
  (:cleanup exchange-drop-start)
  (HttpExchangeStarted HttpExchangePending (:owned))
  (HttpExchangeRejected HttpExchangeRejection HttpExchangeConnection (:owned)))

;: Return the next I/O interest, an informational head, the final response owner, or an error.
(defenum HttpExchangeHeadStep
  (:cleanup exchange-drop-head-step)
  (HttpExchangeHeadPending HttpExchangeInterest HttpExchangePending (:owned))
  (HttpExchangeInformational http.HttpResponseHead HttpExchangePending (:owned))
  (HttpExchangeResponse HttpExchangeBody (:owned))
  (HttpExchangeHeadFailed HttpExchangeError))

;: Transfer an idle connection to its next caller or report that the exchange closed it.
(defenum HttpExchangeDisposition
  (:cleanup exchange-drop-disposition)
  (HttpExchangeReusable HttpExchangeConnection (:owned))
  (HttpExchangeClosed))

;: Report progress into caller storage, readiness, completion with connection disposition, or failure.
(defenum HttpExchangeBodyStep
  (:cleanup exchange-drop-body-step)
  (HttpExchangeBodyPending HttpExchangeInterest HttpExchangeBody (:owned))
  (HttpExchangeBodyData i64 HttpExchangeBody (:owned))
  (HttpExchangeBodyComplete
    http.HttpResponseHead
    body.HttpBodyCompletion
    HttpExchangeCounts
    HttpExchangeDisposition
    (:owned))
  (HttpExchangeBodyFailed HttpExchangeError))

;: Pair decoder construction with its exchange-level framing or trailer error.
(defenum HttpExchangeDecoderResult
  (ExchangeDecoderOk body.HttpBodyDecoder)
  (ExchangeDecoderErr HttpExchangeFailure))

;: Adopt a connected stream. The returned owner is responsible for closing it.
(define (exchange-open [adapter : HttpExchangeAdapter]) : HttpExchangeConnection
  (HttpExchangeConnection adapter))

;: Inspect the unconsumed suffix retained by HttpExchangeUnexpectedSuffix.
(define (exchange-suffix [receive : (& receive HttpExchangeReceive)]) : (&
    receive
    bytes)
  (byte_buf.bytes-slice-view
    (byte_buf.as-bytes (& receive.storage))
    receive.start
    (- receive.end receive.start)))

;: Match one token case-insensitively in a comma-separated Connection field value.
(define (connection-option? [value : (& bytes)] [option : (& bytes)]) : bool
  (let
    [length : i64 (byte_buf.bytes-length value)]
    [cursor : i64 0]
    (while (< cursor length)
      (let
        [start : i64 (head.skip-ows value cursor)]
        [end : i64 (head.skip-token value start)]
        (when
          (http.bytes-eq-ascii-case
            (byte_buf.bytes-slice-view value start (- end start))
            option)
          (return true))
        (set! cursor (+ (head.skip-ows value end) 1))))
    false))

;: Find an option across bounded Connection fields in header order.
(define (connection-header-option?
  [headers : (& source http.HttpHeaders)]
  [option : String]
  [max-value-bytes : i64]) : bool
  (let
    [index : i64 0]
    [option-bytes : (& option bytes) (byte_buf.str-as-bytes (& option))]
    (while (< index (http.headers-len headers))
      (let
        [field : (& source http.HttpHeaderField)
          (http.headers-ref headers index)]
        (when
          (and
            (head.name-eq-string (& field.name) "connection")
            (<= (byte_buf.len (& field.value.bytes)) max-value-bytes)
            (connection-option?
              (http.header-value-bytes (& field.value))
              option-bytes))
          (return true)))
      (set! index (+ index 1)))
    false))

;: Check the I/O buffer bounds, codec limits, and room to count every accepted head.
(define (exchange-limits-valid? [limits : (& HttpExchangeLimits)]) : bool
  (and
    (> limits.io-bytes 0)
    (<= limits.io-bytes 65536)
    (http.head-limits-valid? (& limits.head))
    (>= limits.max-informational 0)
    ;; All informational heads and one final head must fit the aggregate counter.
    (<
      limits.max-informational
      (/ 9223372036854775807 limits.head.max-total-bytes))
    (body.body-decode-limits-valid? (& limits.body))
    (body.body-chunk-limits-valid? (& limits.chunk))
    (trailer.response-trailer-limits-valid? (& limits.trailer))))

;: Compare method bytes against an exact case-sensitive spelling.
(define (method-is? [method : (& source http.HttpMethod)] [spelling : String]) : bool
  (let
    [actual : (& source bytes) (http.method-bytes method)]
    [expected : (& spelling bytes) (byte_buf.str-as-bytes (& spelling))]
    [length : i64 (byte_buf.bytes-length expected)]
    (when (!= (byte_buf.bytes-length actual) length) (return false))
    (for [index (iterator.range 0 length)]
      (when
        (!=
          (byte_buf.bytes-ref actual index)
          (byte_buf.bytes-ref expected index))
        (return false)))
    true))

;: Prepare one bodyless request. Rejection returns the unchanged connection
;: before any transport callback is invoked.
(define (exchange-start
  [connection : HttpExchangeConnection]
  [method : http.HttpMethod]
  [target : http.HttpRequestTarget]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailer-policy : policy.HttpTrailerPolicy]) : HttpExchangeStart
  (when
    (or
      (not (exchange-limits-valid? (& limits)))
      (not (policy.trailer-policy-valid? (& trailer-policy))))
    (return (HttpExchangeRejected (HttpExchangeInvalidLimits) connection)))
  (when
    (method-is? (& method) "CONNECT")
    (return (HttpExchangeRejected (HttpExchangeUnsupportedConnect) connection)))
  (when
    (or
      (< headers.len 0)
      (> headers.len (array-length headers.slots))
      (> headers.len limits.head.max-fields))
    (return
      (HttpExchangeRejected
        (HttpExchangeInvalidRequest
          (http.local-error (http.HttpTooManyFields) 0))
        connection)))
  (let
    [request-method : http.HttpResponseRequestMethod
      (if (method-is? (& method) "HEAD")
        (http.HttpResponseToHead)
        (http.HttpResponseToOther))]
    [expect-name : String "expect"]
    [upgrade-name : String "upgrade"]
    [expect? : bool
      (>=
        (http.headers-find (& headers) (byte_buf.str-as-bytes (& expect-name)))
        0)]
    [upgrade? : bool
      (>=
        (http.headers-find (& headers) (byte_buf.str-as-bytes (& upgrade-name)))
        0)]
    [upgrade-option? : bool
      (connection-header-option?
        (& headers)
        "upgrade"
        limits.head.max-value-bytes)]
    [close-requested : bool
      (connection-header-option?
        (& headers)
        "close"
        limits.head.max-value-bytes)]
    (match (head.serialize-request-head
      method
      target
      headers
      (http.HttpRequestBodyNone)
      limits.head)
      [(HttpRequestSerializeErr error)
        (HttpExchangeRejected (HttpExchangeInvalidRequest error) connection)]
      [(HttpRequestSerializeOk request)
        (cond
          [expect?
            (HttpExchangeRejected (HttpExchangeUnsupportedExpect) connection)]
          [(or upgrade? upgrade-option?)
            (HttpExchangeRejected (HttpExchangeUnsupportedUpgrade) connection)]
          [else
            (HttpExchangeStarted
              (HttpExchangePending
                (HttpExchangeHeadCursor
                  connection
                  (HttpExchangeSending request.bytes)
                  (HttpExchangeReceive
                    (byte_buf.from-array (__tl_make-array u8 limits.io-bytes))
                    0
                    0)
                  limits
                  request-method
                  trailer-policy
                  close-requested
                  0
                  (HttpExchangeCounts 0 0 0 0))))])])))

;: Record the failing phase, byte counts, and whether the peer might have observed a request.
(define (exchange-error
  [phase : HttpExchangePhase]
  [cause : HttpExchangeFailure]
  [counts : HttpExchangeCounts]
  [uncertain-write : bool]) : HttpExchangeError
  (HttpExchangeError
    phase
    cause
    counts
    (if (or
      uncertain-write
      (> counts.request-head-accepted 0)
      (> counts.request-body-accepted 0)
      (> counts.response-head-consumed 0)
      (> counts.response-body-consumed 0))
      (HttpExchangeBytesMayBeObserved)
      (HttpExchangeNoBytesObserved))))

;: Close the active connection and retain the progress recorded before head processing failed.
(define (fail-head
  [pending : HttpExchangeHeadCursor]
  [phase : HttpExchangePhase]
  [cause : HttpExchangeFailure]
  [uncertain-write : bool]) : HttpExchangeHeadStep
  (let
    [counts : HttpExchangeCounts pending.counts]
    (close-head-cursor pending)
    (HttpExchangeHeadFailed (exchange-error phase cause counts uncertain-write))))

;: Translate an interrupted drive operation into the terminal signal used by the body decoder.
(define (interruption [control : HttpExchangeControl]) : body.HttpBodyTerminalSignal
  (match control
    [(HttpExchangeCancel) (body.HttpBodyCancelled)]
    [(HttpExchangeTimeout) (body.HttpBodyTimeout)]
    [(HttpExchangeContinue) (body.HttpBodyIoFailure)]))

;: Offer the receive buffer to the adapter for one bounded read.
(define (exchange-read-once!
  [adapter : (& HttpExchangeAdapter)]
  [receive : (&mut HttpExchangeReceive)]) : HttpExchangeIo
  (adapter.read
    adapter.handle.context
    (byte_buf.as-mut-bytes (&mut receive.storage))))

;: Check that the adapter returned a positive count within the offered range.
(define (valid-progress? [count : i64] [offered : i64]) : bool
  (and (> count 0) (<= count offered)))

;: Construct the decoder selected by the checked head and prepare trailer handling for chunked bodies.
(define (new-exchange-decoder
  [limits : HttpExchangeLimits]
  [transport : body.HttpBodyTransport]
  [plan : http.HttpResponseBodyPlan]
  [trailer-names : (& http.HttpHeaderNameSet)]
  [trailer-policy : policy.HttpTrailerPolicy]) : HttpExchangeDecoderResult
  (let
    [result : body.HttpBodyDecoderNewResult
      (match plan
        [(HttpResponsePlanChunked)
          (match (trailer.response-trailer-parser-new
            limits.trailer
            trailer-policy
            (http.clone-http-header-name-set trailer-names))
            [(HttpResponseTrailerParserNewErr error)
              (return (ExchangeDecoderErr (HttpExchangeTrailerError error)))]
            [(HttpResponseTrailerParserNewOk parser)
              (body.body-decoder-new-chunked
                plan
                transport
                limits.body
                limits.chunk
                parser)])]
        [_ (body.body-decoder-new plan transport limits.body)])]
    (match result
      [(HttpBodyDecoderNewOk decoder) (ExchangeDecoderOk decoder)]
      [(HttpBodyDecoderNewErr error)
        (ExchangeDecoderErr (HttpExchangeBodyError error))])))

;: Classify a completed head and hand the connection to the next parser or body owner.
(define (dispatch-head
  [pending : HttpExchangeHeadCursor]
  [response : http.HttpResponseHead]) : HttpExchangeHeadStep
  (cond
    [(= response.status.code 101)
      (fail-head
        pending
        (HttpExchangeResponseHead)
        (HttpExchangeSwitchingProtocols)
        false)]
    [(< response.status.code 200)
      (if (>= pending.informational pending.limits.max-informational)
        (fail-head
          pending
          (HttpExchangeResponseHead)
          (HttpExchangeTooManyInformational)
          false)
        (match (head.response-parser-new
          pending.limits.head
          pending.method
          (http.HttpConnectDenied))
          [(HttpResponseParserNewErr error)
            (fail-head
              pending
              (HttpExchangeResponseHead)
              (HttpExchangeHeadError error)
              false)]
          [(HttpResponseParserNewOk parser)
            (set! pending.informational (+ pending.informational 1))
            (set!
              pending.close-requested
              (or
                pending.close-requested
                (connection-header-option?
                  (& response.headers)
                  "close"
                  pending.limits.head.max-value-bytes)))
            (set! pending.state (HttpExchangeReceiving parser))
            (HttpExchangeInformational response (HttpExchangePending pending))]))]
    [else
      (match (new-exchange-decoder
        pending.limits
        pending.connection.adapter.transport
        response.body-plan
        (& response.trailer-names)
        pending.trailer-policy)
        [(ExchangeDecoderErr error)
          (exchange-close pending.connection)
          (HttpExchangeHeadFailed
            (exchange-error
              (HttpExchangeResponseBody)
              error
              pending.counts
              false))]
        [(ExchangeDecoderOk decoder)
          (let
            [close-requested : bool
              (or
                pending.close-requested
                (connection-header-option?
                  (& response.headers)
                  "close"
                  pending.limits.head.max-value-bytes))]
            (HttpExchangeResponse
              (HttpExchangeBody
                (HttpExchangeBodyCursor
                  pending.connection
                  response
                  decoder
                  pending.receive
                  close-requested
                  pending.counts))))])]))

;: Initialize the response-head parser after the last request-head byte is accepted.
(define (start-receiving [pending : HttpExchangeHeadCursor]) : HttpExchangeHeadStep
  (match (head.response-parser-new
    pending.limits.head
    pending.method
    (http.HttpConnectDenied))
    [(HttpResponseParserNewErr error)
      (fail-head
        pending
        (HttpExchangeResponseHead)
        (HttpExchangeHeadError error)
        false)]
    [(HttpResponseParserNewOk parser)
      (set! pending.state (HttpExchangeReceiving parser))
      (HttpExchangeHeadPending
        (HttpExchangeAdvance)
        (HttpExchangePending pending))]))

;: Offer one bounded segment of the request head and retain any unwritten suffix.
(define (send-head-step
  [pending : HttpExchangeHeadCursor]
  [request : byte_buf.ByteBuf]) : HttpExchangeHeadStep
  (let
    [phase : HttpExchangePhase (HttpExchangeRequestHead)]
    [offset : i64 pending.counts.request-head-accepted]
    [remaining : i64 (- (byte_buf.len (& request)) offset)]
    [offered : i64 (math.i64-min remaining pending.limits.io-bytes)]
    [adapter : (& pending HttpExchangeAdapter) (& pending.connection.adapter)]
    [io
      (adapter.write
        adapter.handle.context
        (byte_buf.bytes-slice-view
          (byte_buf.as-bytes (& request))
          offset
          offered))]
    (match io
      [(HttpExchangeTerminal signal)
        (fail-head pending phase (HttpExchangeTransport signal) false)]
      [(HttpExchangeWouldBlock)
        (set! pending.state (HttpExchangeSending request))
        (HttpExchangeHeadPending
          (HttpExchangeWritable)
          (HttpExchangePending pending))]
      [(HttpExchangeProgress count)
        (when
          (not (valid-progress? count offered))
          (return
            (fail-head
              pending
              phase
              (HttpExchangeInvalidIoCount count offered)
              true)))
        (set! pending.counts.request-head-accepted (+ offset count))
        (if (= count remaining)
          (start-receiving pending)
          (begin
            (set! pending.state (HttpExchangeSending request))
            (HttpExchangeHeadPending
              (HttpExchangeAdvance)
              (HttpExchangePending pending))))])))

;: Feed available bytes to the head parser and retain the suffix for the next phase.
(define (receive-head-step
  [pending : HttpExchangeHeadCursor]
  [parser : head.HttpResponseParser]) : HttpExchangeHeadStep
  (let
    [phase : HttpExchangePhase (HttpExchangeResponseHead)]
    [capacity : i64 pending.limits.io-bytes]
    (when
      (= pending.receive.start pending.receive.end)
      (match (exchange-read-once!
        (& pending.connection.adapter)
        (&mut pending.receive))
        [(HttpExchangeTerminal signal)
          (return
            (fail-head pending phase (HttpExchangeTransport signal) false))]
        [(HttpExchangeWouldBlock)
          (set! pending.state (HttpExchangeReceiving parser))
          (return
            (HttpExchangeHeadPending
              (HttpExchangeReadable)
              (HttpExchangePending pending)))]
        [(HttpExchangeProgress count)
          (when
            (not (valid-progress? count capacity))
            (return
              (fail-head
                pending
                phase
                (HttpExchangeInvalidIoCount count capacity)
                false)))
          (set! pending.receive.start 0)
          (set! pending.receive.end count)]))
    (let
      [available : i64 (- pending.receive.end pending.receive.start)]
      [result
        (head.response-parser-feed parser (exchange-suffix (& pending.receive)))]
      (match result
        [(HttpResponseFeedNeedInput next consumed)
          (when
            (!= consumed available)
            (return
              (fail-head pending phase (HttpExchangeInvalidCodecProgress) false)))
          (set!
            pending.counts.response-head-consumed
            (+ pending.counts.response-head-consumed consumed))
          (set! pending.receive.start pending.receive.end)
          (set! pending.state (HttpExchangeReceiving next))
          (HttpExchangeHeadPending
            (HttpExchangeAdvance)
            (HttpExchangePending pending))]
        [(HttpResponseFeedComplete response consumed)
          (when
            (not (valid-progress? consumed available))
            (return
              (fail-head pending phase (HttpExchangeInvalidCodecProgress) false)))
          (set! pending.receive.start (+ pending.receive.start consumed))
          (set!
            pending.counts.response-head-consumed
            (+ pending.counts.response-head-consumed consumed))
          (dispatch-head pending response)]
        [(HttpResponseFeedErr error consumed)
          (when
            (or (< consumed 0) (> consumed available))
            (return
              (fail-head pending phase (HttpExchangeInvalidCodecProgress) false)))
          (set!
            pending.counts.response-head-consumed
            (+ pending.counts.response-head-consumed consumed))
          (fail-head pending phase (HttpExchangeHeadError error) false)]))))

;: Dispatch a single send or receive step under the caller's deadline and cancellation decision.
(define (drive-head
  [pending : HttpExchangeHeadCursor]
  [control : HttpExchangeControl]) : HttpExchangeHeadStep
  (match (replace! pending.state (ExchangeDispatchingHead))
    [(HttpExchangeSending request)
      (match control
        [(HttpExchangeContinue) (send-head-step pending request)]
        [_
          (fail-head
            pending
            (HttpExchangeRequestHead)
            (HttpExchangeTransport (interruption control))
            false)])]
    [(HttpExchangeReceiving parser)
      (match control
        [(HttpExchangeContinue) (receive-head-step pending parser)]
        [_
          (fail-head
            pending
            (HttpExchangeResponseHead)
            (HttpExchangeTransport (interruption control))
            false)])]
    [(ExchangeDispatchingHead)
      (fail-head
        pending
        (HttpExchangeResponseHead)
        (HttpExchangeInvalidCodecProgress)
        false)]))

;: Send or receive one finite head step. Parser consumption includes inspected
;: failing bytes. The buffer cursor advances by precisely the codec result.
(define (exchange-head-step
  [pending : HttpExchangePending]
  [control : HttpExchangeControl]) : HttpExchangeHeadStep
  (drive-head pending.cursor control))

;: Close the connection and return the body failure with its wire progress.
(define (fail-body
  [connection : HttpExchangeConnection]
  [cause : HttpExchangeFailure]
  [counts : HttpExchangeCounts]) : HttpExchangeBodyStep
  (exchange-close connection)
  (HttpExchangeBodyFailed
    (exchange-error (HttpExchangeResponseBody) cause counts false)))

;: Classify buffered surplus, extract verified completion, and return or close the connection.
(define (complete-body [stream : HttpExchangeBodyCursor]) : HttpExchangeBodyStep
  (when
    (< stream.receive.start stream.receive.end)
    (return
      (fail-body
        stream.connection
        (HttpExchangeUnexpectedSuffix stream.receive)
        stream.counts)))
  (match (body.body-decoder-into-completion stream.decoder)
    [(HttpBodyCompletionUnavailable _)
      (fail-body
        stream.connection
        (HttpExchangeInvalidCodecProgress)
        stream.counts)]
    [(HttpBodyCompletionOk completion)
      (if (and
        (not stream.close-requested)
        (match completion.kind
          [(HttpBodyReuseEligible) true]
          [_ false]))
        (HttpExchangeBodyComplete
          stream.head
          completion
          stream.counts
          (HttpExchangeReusable stream.connection))
        (begin
          (exchange-close stream.connection)
          (HttpExchangeBodyComplete
            stream.head
            completion
            stream.counts
            (HttpExchangeClosed))))]))

;: Give a transport terminal to the decoder and apply its final disposition.
(define (finish-body
  [stream : HttpExchangeBodyCursor]
  [signal : body.HttpBodyTerminalSignal]) : HttpExchangeBodyStep
  (match (body.body-decoder-finish stream.decoder signal)
    [(HttpBodyFinishComplete decoder)
      (set! stream.decoder decoder)
      (complete-body stream)]
    [(HttpBodyFinishErr _ error)
      (fail-body stream.connection (HttpExchangeBodyError error) stream.counts)]))

;: Decode a bounded input prefix and copy any representation bytes to caller storage.
(define (feed-body
  [stream : HttpExchangeBodyCursor]
  [output : (&mut bytes)]
  [offered : i64]) : HttpExchangeBodyStep
  (let
    [input : (& stream bytes)
      (byte_buf.bytes-slice-view (exchange-suffix (& stream.receive)) 0 offered)]
    [result : (body.HttpBodyFeed stream)
      (body.body-decoder-feed stream.decoder input)]
    [consumed : i64 result.consumed]
    (when
      (or (< consumed 0) (> consumed offered))
      (return
        (fail-body
          stream.connection
          (HttpExchangeInvalidCodecProgress)
          stream.counts)))
    (set!
      stream.counts.response-body-consumed
      (+ stream.counts.response-body-consumed consumed))
    (match result.step
      [(HttpBodyError _ error)
        (fail-body
          stream.connection
          (HttpExchangeBodyError error)
          stream.counts)]
      [(HttpBodyData data)
        (let
          [view : (& data bytes) (body.body-data-view (& data))]
          [length : i64 (byte_buf.bytes-length view)]
          (when
            (or (<= length 0) (> length consumed))
            (return
              (fail-body
                stream.connection
                (HttpExchangeInvalidCodecProgress)
                stream.counts)))
          (when
            (> length (byte_buf.bytes-mut-length output))
            (return
              (fail-body
                stream.connection
                (HttpExchangeBodyCapExceeded)
                stream.counts)))
          (for [index (iterator.range 0 length)]
            (byte_buf.bytes-set! output index (byte_buf.bytes-ref view index)))
          (set! stream.decoder (body.body-data-resume data))
          (set! stream.receive.start (+ stream.receive.start consumed))
          (HttpExchangeBodyData length (HttpExchangeBody stream)))]
      [(HttpBodyNeedInput decoder)
        (when
          (!= consumed offered)
          (return
            (fail-body
              stream.connection
              (HttpExchangeInvalidCodecProgress)
              stream.counts)))
        (set! stream.decoder decoder)
        (set! stream.receive.start (+ stream.receive.start consumed))
        (HttpExchangeBodyPending
          (HttpExchangeAdvance)
          (HttpExchangeBody stream))]
      [(HttpBodyComplete decoder)
        (set! stream.decoder decoder)
        (set! stream.receive.start (+ stream.receive.start consumed))
        (complete-body stream)])))

;: Advance the active decoder using buffered bytes, one bounded read, or a terminal signal.
(define (drive-body
  [stream : HttpExchangeBodyCursor]
  [control : HttpExchangeControl]
  [output : (&mut bytes)]
  [bounded? : bool]) : HttpExchangeBodyStep
  (match (body.body-decoder-disposition (& stream.decoder))
    [(HttpBodyOpen) unit]
    [(HttpBodyPoisonedIncomplete error)
      (return
        (fail-body
          stream.connection
          (HttpExchangeBodyError error)
          stream.counts))]
    [_
      (match control
        [(HttpExchangeContinue) unit]
        [_ (set! stream.close-requested true)])
      (return (complete-body stream))])
  (match control
    [(HttpExchangeContinue) unit]
    [_ (return (finish-body stream (interruption control)))])
  (let
    [output-capacity : i64 (byte_buf.bytes-mut-length output)]
    (when
      (and (= output-capacity 0) (not bounded?))
      (return
        (HttpExchangeBodyPending (HttpExchangeOutput) (HttpExchangeBody stream))))
    (when
      (= stream.receive.start stream.receive.end)
      (let
        [capacity : i64 (byte_buf.len (& stream.receive.storage))]
        (match (exchange-read-once!
          (& stream.connection.adapter)
          (&mut stream.receive))
          [(HttpExchangeTerminal signal) (return (finish-body stream signal))]
          [(HttpExchangeWouldBlock)
            (return
              (HttpExchangeBodyPending
                (HttpExchangeReadable)
                (HttpExchangeBody stream)))]
          [(HttpExchangeProgress count)
            (when
              (not (valid-progress? count capacity))
              (return
                (fail-body
                  stream.connection
                  (HttpExchangeInvalidIoCount count capacity)
                  stream.counts)))
            (set! stream.receive.start 0)
            (set! stream.receive.end count)])))
    (let
      [available : i64 (- stream.receive.end stream.receive.start)]
      [offered : i64
        (if (= output-capacity 0)
          1
          (math.i64-min available output-capacity))]
      (feed-body stream output offered))))

;: Fill caller storage with the next representation bytes, or advance framing.
;: Interruption after framing completion closes the transport and preserves
;: completion. Only an open decoder receives a terminal.
(define (exchange-body-step
  [stream : HttpExchangeBody]
  [control : HttpExchangeControl]
  [output : (&mut bytes)]) : HttpExchangeBodyStep
  (drive-body stream.cursor control output false))

;: Like exchange-body-step, but an empty output advances framing or EOF and
;: closes on the first additional payload byte, before copying it.
(define (exchange-body-step-bounded
  [stream : HttpExchangeBody]
  [output : (&mut bytes)]) : HttpExchangeBodyStep
  (drive-body stream.cursor (HttpExchangeContinue) output true))