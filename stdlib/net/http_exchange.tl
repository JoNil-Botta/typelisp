;# One outstanding HTTP/1.1 request over a caller-supplied duplex transport.
;#
;# From a checkout, use `--stdlib-root stdlib` to resolve this module and
;# its codec dependencies. Installed-compiler packaging is tracked in #10405.
;#
;# Wrap a connected transport with exchange-adapter, exchange-tcp-adapter or
;# exchange-tls-adapter and move it to exchange-open. A TLS transport reports
;# close_notify as the end of the stream and a close without it, or an alert,
;# as an incomplete close.
;# Pass the connection to exchange-start for a bodyless origin-form request, or
;# exchange-start-upload with caller-pushed bytes, or exchange-start-source
;# to transfer a bounded body source. A source-driven exchange owns its
;# attempt through rejection, failure, the final response head or abandonment.
;# Advance it with exchange-source-step. The terminal report carries source
;# counts and its close outcome independently of the connection's disposition.
;# EOF yields HttpExchangeAdvance before trailers are finalized. Recheck
;# cancellation and the deadline on that step as on any other step. To poll
;# live cancellation around producer callbacks, use exchange-source-step-with-cancellation.
;# Expect (including 100-continue), CONNECT, and switching protocols are unsupported.
;#
;# Drive uploads with exchange-upload-step, presenting borrowed payload bytes
;# or an explicit finish with trailers. Advance input by the change in
;# request-payload-consumed; retry the unconsumed suffix or a finish until
;# exchange-upload-finish-accepted? is true. At most one encoded frame is
;# staged. HttpExchangeUploadInput waits for readable transport or caller
;# input; HttpExchangeDuplex waits for readability or writability. If a final
;# head arrives before finish and full transmission, the response body can
;# still be read, and its connection is closed at completion.
;#
;# Each head, upload, or body step makes at most one bounded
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
(import stdlib.crypto_secret as secret)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.url)
(import stdlib.string)
(import stdlib.math)
(import stdlib.net.http_types as http)
(import stdlib.net.http_head_codec as head)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_trailer as trailer)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.tls_stream as tls)

;: A terminal or WouldBlock transfers zero bytes. Progress must be positive
;: and no larger than the offered view, for both reads and writes.
(defenum HttpExchangeIo
  (:must-use)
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

;: Move-only callback stream backed by caller-supplied transport callbacks.
(defstruct HttpExchangeCallbackStream
  (:cleanup close-callback-stream)
  (handle HttpExchangeClose (:opaque) (:cleanup close-transport))
  (read (-> i64 (&mut buffer bytes) HttpExchangeIo) (:opaque))
  (write (-> i64 (& buffer bytes) HttpExchangeIo) (:opaque)))

;: Move-only TCP stream paired with its reusable nonblocking probe buffer.
(defstruct HttpExchangeTcpStream
  (:cleanup close-tcp-stream)
  (stream net.TcpStream (:opaque) (:owned))
  (probe byte_buf.ByteBuf (:opaque)))

;: Move-only verified TLS stream and its reusable idle-probe buffer.
;: Dropping it aborts without an alert; `exchange-close-notify` closes it
;: gracefully.
(defstruct HttpExchangeTlsStream
  (:cleanup close-tls-stream)
  (stream tls.TlsStream (:opaque) (:owned))
  (probe byte_buf.ByteBuf (:opaque)))

;: Move-only transport backing an exchange adapter.
(defenum HttpExchangeStream
  (:cleanup close-exchange-stream)
  (ExchangeCallbackStream HttpExchangeCallbackStream (:owned))
  (ExchangeTcpStream HttpExchangeTcpStream (:owned))
  (ExchangeTlsStream HttpExchangeTlsStream (:owned)))

;: Move-only owner of a connected transport.
(defstruct HttpExchangeAdapter
  (:cleanup close-adapter)
  (stream HttpExchangeStream (:opaque) (:owned))
  (limits net.NetLimits (:opaque))
  (transport body.HttpBodyTransport (:opaque)))

;: Adopt an exclusively owned context once. Callbacks are finite and retain no
;: buffer borrows. Close consumes the transport even if the underlying close fails.
(define (exchange-adapter
  [context : i64]
  [read : (-> i64 (&mut buffer bytes) HttpExchangeIo)]
  [write : (-> i64 (& buffer bytes) HttpExchangeIo)]
  [close : (-> i64 unit)]
  [transport : body.HttpBodyTransport]) : HttpExchangeAdapter
  (HttpExchangeAdapter
    (ExchangeCallbackStream
      (HttpExchangeCallbackStream (HttpExchangeClose context close) read write))
    (net.default-limits)
    transport))

;: Adopt a connected TCP stream with its initial phase I/O limits.
(define (exchange-tcp-adapter [stream : net.TcpStream] [limits : net.NetLimits]) : HttpExchangeAdapter
  (HttpExchangeAdapter
    (ExchangeTcpStream
      (HttpExchangeTcpStream
        stream
        (byte_buf.from-array (__tl_make-array u8 1))))
    limits
    (body.HttpBodyPlainTransport)))

;: Adopt an authenticated TLS stream with its initial phase I/O limits.
(define (exchange-tls-adapter [stream : tls.TlsStream] [limits : net.NetLimits]) : HttpExchangeAdapter
  (HttpExchangeAdapter
    (ExchangeTlsStream
      (HttpExchangeTlsStream
        stream
        (byte_buf.from-array (__tl_make-array u8 1))))
    limits
    (body.HttpBodyTlsTransport)))

;: Exclusive idle transport, either newly opened or returned by completion.
(defstruct HttpExchangeConnection
  (:cleanup exchange-close)
  (adapter HttpExchangeAdapter (:opaque) (:owned)))

;: Nonblocking read attempts an idle TLS probe makes before reporting ready.
(define tls-probe-attempts : i64
  4)

;: Work budget of the close_notify sent by `exchange-close-notify`.
(define tls-close-work : i64
  2)

;: Close an idle connection. A TLS transport first sends close_notify under
;: a two-unit work budget, so a stalled peer cannot hold the caller; a failed
;: TLS stream has already closed. Other transports close as on drop.
(define (exchange-close-notify [connection : HttpExchangeConnection]) : unit
  (let
    [adapter connection.adapter]
    (match adapter.stream
      [(ExchangeTlsStream secure)
        (match (tls.close
          secure.stream
          (net.NetLimits
            (net.NoDeadline)
            adapter.limits.canceled
            tls-close-work))
          [(TlsClosed) unit]
          [(TlsCloseFailed _) unit])]
      [(ExchangeTcpStream tcp) (close-tcp-stream tcp)]
      [(ExchangeCallbackStream callback) (close-callback-stream callback)])))

;: Outcome of a nonblocking idle-socket check before reusing a connection.
;: Only Ready returns the live connection; Closed and UnexpectedData close it.
(defenum HttpExchangeIdleProbe
  (:must-use)
  (:cleanup exchange-drop-idle-probe)
  (HttpExchangeIdleReady HttpExchangeConnection (:owned))
  (HttpExchangeIdleClosed)
  (HttpExchangeIdleUnexpectedData))

;: Update the phase I/O limits on a TCP-backed adapter. Callback adapters ignore limits.
(define (adapter-set-limits!
  [adapter : (&mut HttpExchangeAdapter)]
  [limits : net.NetLimits]) : unit
  (set! adapter.limits limits))

;: Update the phase I/O limits on an idle connection.
(define (exchange-connection-set-limits!
  [connection : (&mut HttpExchangeConnection)]
  [limits : net.NetLimits]) : unit
  (adapter-set-limits! (&mut connection.adapter) limits))

;: Inspect the wire transport kind of an idle connection.
(define (exchange-connection-transport
  [connection : (& HttpExchangeConnection)]) : body.HttpBodyTransport
  (match (& connection.adapter.transport)
    [(HttpBodyPlainTransport) (body.HttpBodyPlainTransport)]
    [(HttpBodyTlsTransport) (body.HttpBodyTlsTransport)]))

;: Probe an idle connection without consuming buffered bytes.
;: TCP streams use nonblocking MSG_PEEK; callback adapters report ready.
;: Closed or unexpected-data connections are closed before returning.
(define (exchange-connection-probe-idle! [connection : HttpExchangeConnection]) : HttpExchangeIdleProbe
  (let
    [adapter connection.adapter]
    [limits adapter.limits]
    [transport adapter.transport]
    (match adapter.stream
      [(ExchangeCallbackStream cb)
        (HttpExchangeIdleReady
          (HttpExchangeConnection
            (HttpExchangeAdapter (ExchangeCallbackStream cb) limits transport)))]
      [(ExchangeTcpStream tcp)
        (let
          [kind : i64 1]
          [attempt : i64 0]
          [done : bool false]
          (while (and (not done) (< attempt 4))
            (let
              [result : net.NetIoResult
                (net.tcp-stream-try-peek!
                  (&mut tcp.stream)
                  (byte_buf.as-mut-bytes (&mut tcp.probe))
                  0
                  1)]
              (match result.status
                [(Ok)
                  (set!
                    kind
                    (cond
                      [(and
                          result.eof?
                          (= result.count 0)
                          (not result.truncated?))
                        1]
                      [(and
                          (not result.eof?)
                          (not result.truncated?)
                          (= result.count 1))
                        2]
                      [else 1]))
                  (set! done true)]
                [(Err failure)
                  (match failure.kind
                    [(WouldBlock)
                      (set! kind 0)
                      (set! done true)]
                    [(Interrupted) (+= attempt 1)]
                    [_
                      (set! kind 1)
                      (set! done true)])])))
          (cond
            [(= kind 0)
              (HttpExchangeIdleReady
                (HttpExchangeConnection
                  (HttpExchangeAdapter (ExchangeTcpStream tcp) limits transport)))]
            [(= kind 2)
              (close-tcp-stream tcp)
              (HttpExchangeIdleUnexpectedData)]
            [else
              (close-tcp-stream tcp)
              (HttpExchangeIdleClosed)]))]
      [(ExchangeTlsStream secure)
        ;; Nonblocking attempts of one work unit each, which never wait. A
        ;; single attempt feeds at most one record, so a few more see a
        ;; close_notify that arrived together with an earlier record (such as
        ;; a late session ticket).
        (let
          [verdict : i64 0]
          [attempt : i64 0]
          (while (< attempt tls-probe-attempts)
            (match (tls.read
              secure.stream
              (byte_buf.as-mut-bytes (&mut secure.probe))
              (net.NetLimits (net.NoDeadline) limits.canceled 1))
              [(tls.TlsStreamIo io next)
                (set! secure.stream next)
                (match io
                  [(tls.TlsWouldBlock) (set! attempt (+ attempt 1))]
                  [(tls.TlsProgress _)
                    (set! verdict 2)
                    (set! attempt tls-probe-attempts)]
                  [_
                    (set! verdict 1)
                    (set! attempt tls-probe-attempts)])]))
          (cond
            [(= verdict 0)
              (HttpExchangeIdleReady
                (HttpExchangeConnection
                  (HttpExchangeAdapter
                    (ExchangeTlsStream secure)
                    limits
                    transport)))]
            [(= verdict 2)
              (close-tls-stream secure)
              (HttpExchangeIdleUnexpectedData)]
            [else
              (close-tls-stream secure)
              (HttpExchangeIdleClosed)]))])))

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
  (HttpExchangeDuplex)
  (HttpExchangeUploadInput)
  (HttpExchangeOutput))

;: Identify the request or response stage that recorded an exchange error.
(defenum HttpExchangePhase
  (HttpExchangeRequestHead)
  (HttpExchangeRequestBody)
  (HttpExchangeResponseHead)
  (HttpExchangeResponseBody))

;: Count transferred wire bytes for each head and body. Upload payload
;: consumed counts bytes staged from the caller. Payload accepted counts the
;: subset written to the transport, excluding chunk framing and trailers.
(defstruct HttpExchangeCounts
  (request-head-accepted i64)
  (request-body-accepted i64)
  (response-head-consumed i64)
  (response-body-consumed i64)
  (request-payload-consumed i64)
  (request-payload-accepted i64))

;: Return an owned copy of the cumulative wire and payload counters.
(define (copy-exchange-counts [counts : (& HttpExchangeCounts)]) : HttpExchangeCounts
  (HttpExchangeCounts
    counts.request-head-accepted
    counts.request-body-accepted
    counts.response-head-consumed
    counts.response-body-consumed
    counts.request-payload-consumed
    counts.request-payload-accepted))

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
  (HttpExchangeRequestBodyError encode.HttpRequestBodyError)
  (HttpExchangeSourceError source.HttpBodySourceError)
  (HttpExchangeBodyError body.HttpBodyDecodeError)
  (HttpExchangeTrailerError trailer.HttpResponseTrailerError)
  (HttpExchangeTooManyInformational)
  (HttpExchangeSwitchingProtocols)
  (HttpExchangeUnexpectedUploadInput)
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
  (HttpExchangeInvalidAuthority)
  (HttpExchangeInvalidLimits)
  (HttpExchangeInvalidRequest http.HttpHeadError)
  (HttpExchangeInvalidUpload encode.HttpRequestBodyError)
  (HttpExchangeInvalidSource)
  (HttpExchangeDedicatedAuthorization)
  (HttpExchangeUnsupportedExpect)
  (HttpExchangeUnsupportedUpgrade)
  (HttpExchangeUnsupportedConnect))

;: Track pending request bytes or the parser for the next response head.
(defenum HttpExchangeHeadState
  (HttpExchangeSending byte_buf.ByteBuf)
  (HttpExchangeReceiving head.HttpResponseParser)
  (ExchangeDispatchingHead))

;: Select bodyless setup or supply the upload intent and encoder limits.
(defenum HttpExchangeRequestMode
  (ExchangeBodyless)
  (ExchangeEmptyFixed)
  (ExchangeUpload http.HttpRequestBodyIntent encode.HttpRequestBodyLimits))

;: Borrow a payload slice or trailers for this step, or drive without input.
(defenum HttpExchangeUploadInput
  (:lifetimes input)
  (HttpExchangeUploadPoll)
  (HttpExchangeUploadPush (& input bytes))
  (HttpExchangeUploadFinish (& input http.HttpHeaders)))

;: Clear staging before releasing its backing storage.
(define (wipe-upload-buffer [buffer : byte_buf.ByteBuf]) : unit
  (source.body-wipe! (byte_buf.as-mut-bytes (&mut buffer))))

;: Reuse the same backing storage for each frame. The payload interval excludes framing.
(defstruct HttpExchangeUpload
  (encoder encode.HttpRequestBodyEncoder)
  (frame byte_buf.ByteBuf)
  (offset i64)
  (payload-start i64)
  (payload-length i64))

;: Separate upload completion from response parser progress.
(defenum HttpExchangeUploadState
  (ExchangeNoUpload)
  (ExchangeUploading HttpExchangeUpload)
  (ExchangeUploadComplete))

;: Clear any frame still held by the upload state.
(define (wipe-upload-state [upload : HttpExchangeUploadState]) : unit
  (match upload
    [(ExchangeUploading live) (wipe-upload-buffer live.frame)]
    [_ unit]))

;: Clear any live frame on abandonment or failure of an active exchange.
(defstruct HttpExchangeActiveUpload
  (:cleanup close-active-upload)
  (state HttpExchangeUploadState (:cleanup wipe-upload-state)))

;: Own the connection, receive storage, and framing state until a final head arrives.
(defstruct HttpExchangeHeadCursor
  (:cleanup close-head-cursor)
  (identity String (:opaque))
  (request-plan http.HttpRequestBodyPlan (:opaque))
  (connection HttpExchangeConnection (:opaque) (:owned))
  (state HttpExchangeHeadState (:opaque))
  (upload HttpExchangeActiveUpload (:opaque) (:owned))
  (probe-upload bool (:opaque))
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

;: Update the phase I/O limits on an active head or upload exchange.
(define (exchange-pending-set-limits!
  [pending : (&mut HttpExchangePending)]
  [limits : net.NetLimits]) : unit
  (adapter-set-limits! (&mut pending.cursor.connection.adapter) limits))

;: True once the request head and any upload body have been completely written
;: and the exchange is waiting purely for the response head.
(define (exchange-pending-awaiting-response?
  [pending : (& HttpExchangePending)]) : bool
  (and
    (match (& pending.cursor.state)
      [(HttpExchangeReceiving _) true]
      [_ false])
    (match (& pending.cursor.upload.state)
      [(ExchangeUploading _) false]
      [_ true])))

;: Own the checked final head, buffered input and decoder until completion or failure.
(defstruct HttpExchangeBodyCursor
  (:cleanup close-body-cursor)
  (identity String (:opaque))
  (request-plan http.HttpRequestBodyPlan (:opaque))
  (source-origin source.HttpBodyAttemptOrigin (:opaque))
  (trailer-policy policy.HttpTrailerPolicy (:opaque))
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

;: Update the phase I/O limits on an open response body stream.
(define (exchange-body-set-limits!
  [stream : (&mut HttpExchangeBody)]
  [limits : net.NetLimits]) : unit
  (adapter-set-limits! (&mut stream.cursor.connection.adapter) limits))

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
    (copy-exchange-counts (& stream.cursor.counts))
    (body.body-decoder-decoded (& stream.cursor.decoder))
    (body.body-decoder-remaining (& stream.cursor.decoder))))

;: Return an active exchange or a setup error with the original idle connection.
(defenum HttpExchangeStart
  (:must-use)
  (:cleanup exchange-drop-start)
  (HttpExchangeStarted HttpExchangePending (:owned))
  (HttpExchangeRejected HttpExchangeRejection HttpExchangeConnection (:owned)))

;: Return the next I/O interest, an informational head, the final response owner, or an error.
(defenum HttpExchangeHeadStep
  (:must-use)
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
  (:must-use)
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

;: Record producer work and the outcome of retiring the attempt independently
;: of the exchange error or connection disposition.
(defstruct HttpExchangeSourceReport
  (counts source.HttpBodySourceCounts)
  (close source.HttpBodyClose))

;: Carry the source close result even while the last encoded frame is pending.
(defenum HttpExchangeSourceClose
  (ExchangeSourceLive)
  (ExchangeSourceRetired source.HttpBodyClose))

;: Own one attempt and its bounded producer staging area.
(defstruct HttpExchangeSourceDriver
  (:lifetimes input)
  (:cleanup close-source-driver)
  (attempt (source.HttpBodySource input) (:opaque) (:owned))
  (staging byte_buf.ByteBuf (:opaque) (:cleanup wipe-upload-buffer))
  (size i64 (:opaque))
  (close HttpExchangeSourceClose (:opaque)))

;: One exchange owns one source attempt. Dropping it aborts the upload.
(defstruct HttpExchangeSourcePending
  (:lifetimes input)
  (:cleanup exchange-abandon-source)
  (pending HttpExchangePending (:opaque) (:owned))
  (driver (HttpExchangeSourceDriver input) (:opaque) (:owned)))

;: Update the phase I/O limits on a source-driven exchange.
(define (exchange-source-set-limits!
  [pending : (&mut (HttpExchangeSourcePending input))]
  [limits : net.NetLimits]) : unit
  (exchange-pending-set-limits! (&mut pending.pending) limits))

;: True once a source-driven exchange has finished writing the request head and
;: body and is waiting purely for the response head.
(define (exchange-source-awaiting-response?
  [pending : (& (HttpExchangeSourcePending input))]) : bool
  (exchange-pending-awaiting-response? (& pending.pending)))

;: On preflight rejection the source is closed and the idle connection is returned.
(defenum HttpExchangeSourceStart
  (:must-use)
  (:lifetimes input)
  (:cleanup exchange-drop-source-start)
  (HttpExchangeSourceStarted (HttpExchangeSourcePending input) (:owned))
  (HttpExchangeSourceRejected
    HttpExchangeRejection
    HttpExchangeSourceReport
    HttpExchangeConnection
    (:owned)))

;: Final responses transfer the unread body and its connection owner. A failed
;: head step closes the connection. In both cases the source is already retired.
(defenum HttpExchangeSourceStep
  (:must-use)
  (:lifetimes input)
  (:cleanup exchange-drop-source-step)
  (HttpExchangeSourcePendingStep
    HttpExchangeInterest
    (HttpExchangeSourcePending input)
    (:owned))
  (HttpExchangeSourceInformational
    http.HttpResponseHead
    (HttpExchangeSourcePending input)
    (:owned))
  (HttpExchangeSourceResponse
    HttpExchangeBody
    (:owned)
    HttpExchangeSourceReport)
  (HttpExchangeSourceFailed HttpExchangeError HttpExchangeSourceReport))

;: Pair decoder construction with its exchange-level framing or trailer error.
(defenum HttpExchangeDecoderResult
  (:must-use)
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

;: Validated public wire head and the policy needed to receive its response.
(defstruct HttpPreparedExchange
  (identity String (:opaque))
  (destination String (:opaque))
  (request-plan http.HttpRequestBodyPlan (:opaque))
  (wire byte_buf.ByteBuf (:opaque))
  (upload HttpExchangeUploadState (:opaque))
  (limits HttpExchangeLimits (:opaque))
  (method http.HttpResponseRequestMethod (:opaque))
  (trailers policy.HttpTrailerPolicy (:opaque))
  (close-requested bool (:opaque)))

;: Return a checked public request or its preflight rejection before a
;: connection is supplied.
(defenum HttpExchangePreparation
  (:must-use)
  (HttpPrepared HttpPreparedExchange)
  (HttpPreparationRejected HttpExchangeRejection))

;: Borrow the serialized public request head for the lifetime of the prepared
;: exchange.
(define (prepared-wire [request : (& r HttpPreparedExchange)]) : (& r bytes)
  (byte_buf.as-bytes (& request.wire)))

;: Compare the transport's canonical destination attestation to the prepared
;: URL. Preparations without a URL cannot bind a destination.
(define (prepared-destination-matches?
  [request : (& HttpPreparedExchange)]
  [destination : (& str)]) : bool
  (and
    (> (string-length request.destination) 0)
    (string.eq request.destination destination)))

;: Borrow the exact checked framing that this preparation will emit.
(define (prepared-request-plan [request : (& r HttpPreparedExchange)]) : (&
    r
    http.HttpRequestBodyPlan)
  (& request.request-plan))

;: Validate and serialize before acquiring a transport.
(define (prepare-request
  [method : http.HttpMethod]
  [target : http.HttpRequestTarget]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailer-policy : policy.HttpTrailerPolicy]
  [mode : HttpExchangeRequestMode]) : HttpExchangePreparation
  (when
    (or
      (not (exchange-limits-valid? (& limits)))
      (not (policy.trailer-policy-valid? (& trailer-policy))))
    (return (HttpPreparationRejected (HttpExchangeInvalidLimits))))
  (when
    (method-is? (& method) "CONNECT")
    (return (HttpPreparationRejected (HttpExchangeUnsupportedConnect))))
  (when
    (or
      (< headers.len 0)
      (> headers.len (array-length headers.slots))
      (> headers.len limits.head.max-fields))
    (return
      (HttpPreparationRejected
        (HttpExchangeInvalidRequest
          (http.local-error (http.HttpTooManyFields) 0)))))
  (let
    [request-method : http.HttpResponseRequestMethod
      (if (method-is? (& method) "HEAD")
        (http.HttpResponseToHead)
        (http.HttpResponseToOther))]
    [authorization : String "authorization"]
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
    [intent : http.HttpRequestBodyIntent
      (match (& mode)
        [(ExchangeBodyless) (http.HttpRequestBodyNone)]
        [(ExchangeEmptyFixed) (http.HttpRequestBodyFixed 0)]
        [(ExchangeUpload intent _) intent])]
    (when
      (>=
        (http.headers-find
          (& headers)
          (byte_buf.str-as-bytes (& authorization)))
        0)
      (return (HttpPreparationRejected (HttpExchangeDedicatedAuthorization))))
    (match (head.serialize-request-head
      method
      target
      headers
      intent
      limits.head)
      [(HttpRequestSerializeErr error)
        (HttpPreparationRejected (HttpExchangeInvalidRequest error))]
      [(HttpRequestSerializeOk request)
        (cond
          [expect? (HttpPreparationRejected (HttpExchangeUnsupportedExpect))]
          [(or upgrade? upgrade-option?)
            (HttpPreparationRejected (HttpExchangeUnsupportedUpgrade))]
          [else
            (let
              [framing
                (http.clone-http-request-body-plan (& request.body-plan))]
              [upload : HttpExchangeUploadState
                (match mode
                  [(or (ExchangeBodyless) (ExchangeEmptyFixed))
                    (ExchangeNoUpload)]
                  [(ExchangeUpload _ upload-limits)
                    (when
                      (> upload-limits.max-frame-bytes 65536)
                      (return
                        (HttpPreparationRejected (HttpExchangeInvalidLimits))))
                    (match (encode.request-body-encoder-new
                      request.body-plan
                      upload-limits)
                      [(HttpRequestBodyNewErr error)
                        (return
                          (HttpPreparationRejected
                            (HttpExchangeInvalidUpload error)))]
                      [(HttpRequestBodyNewOk encoder)
                        (ExchangeUploading
                          (HttpExchangeUpload
                            encoder
                            (byte_buf.with-capacity
                              upload-limits.max-frame-bytes)
                            0
                            0
                            0))])])]
              (HttpPrepared
                (HttpPreparedExchange
                  ""
                  ""
                  framing
                  request.bytes
                  upload
                  limits
                  request-method
                  trailer-policy
                  close-requested)))])])))

;: Transfer an idle connection to the prepared request and initialize its send
;: cursor and response buffer.
(define (begin-prepared
  [connection : HttpExchangeConnection]
  [request : HttpPreparedExchange]) : HttpExchangePending
  (HttpExchangePending
    (HttpExchangeHeadCursor
      request.identity
      request.request-plan
      connection
      (HttpExchangeSending request.wire)
      (HttpExchangeActiveUpload request.upload)
      true
      (HttpExchangeReceive
        (byte_buf.from-array (__tl_make-array u8 request.limits.io-bytes))
        0
        0)
      request.limits
      request.method
      request.trailers
      request.close-requested
      0
      (HttpExchangeCounts 0 0 0 0 0 0))))

;: Transport implementation boundary. The caller must attest that all
;: accepted bytes of this exact prepared request and its checked sensitive
;: field have already been sent on this connection.
(unsafe
  (define (receive-after-send [pending : HttpExchangePending] [accepted : i64]) : HttpExchangeHeadStep
    (set! pending.cursor.counts.request-head-accepted accepted)
    (start-receiving pending.cursor)))

;: Validate a bodyless request before opening its transport.
(define (prepare-bodyless
  [method : http.HttpMethod]
  [target : http.HttpRequestTarget]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailer-policy : policy.HttpTrailerPolicy]) : HttpExchangePreparation
  (prepare-request
    method
    target
    headers
    limits
    trailer-policy
    (ExchangeBodyless)))

;: Serialize the target from its URL and bind the method and canonical origin
;: to that wire request. Only URL-prepared responses can authorize a retry.
(define (prepare-url-request
  [method : http.HttpMethod]
  [destination : (& url.HttpUrl)]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailers : policy.HttpTrailerPolicy]
  [mode : HttpExchangeRequestMode]) : HttpExchangePreparation
  (let
    [name : String "host"]
    [identity (redirect.redirect-identity (& method) destination)]
    (unless
      (and (> headers.len 0) (<= headers.len (array-length headers.slots)))
      (return (HttpPreparationRejected (HttpExchangeInvalidAuthority))))
    (let
      [index (http.headers-find (& headers) (byte_buf.str-as-bytes (& name)))]
      (when
        (< index 0)
        (return (HttpPreparationRejected (HttpExchangeInvalidAuthority))))
      (let
        [field (http.headers-ref (& headers) index)]
        (unless
          (string.eq
            (byte_buf.bytes-to-string (http.header-value-bytes (& field.value)))
            (redirect.redirect-host-value destination))
          (return (HttpPreparationRejected (HttpExchangeInvalidAuthority))))))
    (match (prepare-request
      method
      (http.HttpRequestTarget
        (byte_buf.from-string (url.http-url-request-target destination)))
      headers
      limits
      trailers
      mode)
      [(HttpPrepared prepared)
        (set! prepared.identity identity)
        (set! prepared.destination (url.http-url-identity-key destination))
        (HttpPrepared prepared)]
      [(HttpPreparationRejected reason) (HttpPreparationRejected reason)])))

;: Prepare a URL-bound request without upload input.
(define (prepare-url-bodyless
  [method : http.HttpMethod]
  [destination : (& url.HttpUrl)]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailers : policy.HttpTrailerPolicy]) : HttpExchangePreparation
  (prepare-url-request
    method
    destination
    headers
    limits
    trailers
    (ExchangeBodyless)))

;: Check the method and URL recorded by the exchange that produced this response.
(define (response-matches?
  [response : (& HttpExchangeBody)]
  [request : (& redirect.HttpRedirectRequest)]) : bool
  (string.eq
    response.cursor.identity
    (redirect.redirect-identity (& request.method) (& request.url))))

;: Borrow the framing of the checked request that produced this response.
(define (response-request-plan [response : (& r HttpExchangeBody)]) : (&
    r
    http.HttpRequestBodyPlan)
  (& response.cursor.request-plan))

;: Inspect the factory provenance of the source that produced this response.
(define (response-source-origin [response : (& HttpExchangeBody)]) : source.HttpBodyAttemptOrigin
  (match (& response.cursor.source-origin)
    [(HttpBodyIndependentAttempt) (source.HttpBodyIndependentAttempt)]
    [(HttpBodyFactoryAttempt token) (source.HttpBodyFactoryAttempt token)]))

;: Copy the response trailer policy for the next exchange in this request.
(define (response-trailer-policy [response : (& HttpExchangeBody)]) : policy.HttpTrailerPolicy
  (policy.clone-http-trailer-policy (& response.cursor.trailer-policy)))

;: Adopt the connection only when request preparation succeeds.
(define (prepare-exchange
  [connection : HttpExchangeConnection]
  [method : http.HttpMethod]
  [target : http.HttpRequestTarget]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailer-policy : policy.HttpTrailerPolicy]
  [mode : HttpExchangeRequestMode]) : HttpExchangeStart
  (match (prepare-request method target headers limits trailer-policy mode)
    [(HttpPrepared prepared)
      (HttpExchangeStarted (begin-prepared connection prepared))]
    [(HttpPreparationRejected reason) (HttpExchangeRejected reason connection)]))

;: Prepare one bodyless request. Setup rejection returns the idle connection.
(define (exchange-start
  [connection : HttpExchangeConnection]
  [method : http.HttpMethod]
  [target : http.HttpRequestTarget]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailer-policy : policy.HttpTrailerPolicy]) : HttpExchangeStart
  (prepare-exchange
    connection
    method
    target
    headers
    limits
    trailer-policy
    (ExchangeBodyless)))

;: Prepare a request with an explicitly driven body. Frames are capped at 64 KiB.
;: The request head generates the plan used by the encoder. Setup rejection
;: returns the idle connection before any I/O.
(define (exchange-start-upload
  [connection : HttpExchangeConnection]
  [method : http.HttpMethod]
  [target : http.HttpRequestTarget]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailer-policy : policy.HttpTrailerPolicy]
  [intent : http.HttpRequestBodyIntent]
  [upload-limits : encode.HttpRequestBodyLimits]) : HttpExchangeStart
  (prepare-exchange
    connection
    method
    target
    headers
    limits
    trailer-policy
    (ExchangeUpload intent upload-limits)))

;: Retire a live attempt or report its earlier close after EOF or producer failure.
(define (retire-source [driver : (HttpExchangeSourceDriver input)]) : HttpExchangeSourceReport
  (let
    [close : source.HttpBodyClose
      (match driver.close
        [(ExchangeSourceLive)
          (source.poison-body-source! (&mut driver.attempt))]
        [(ExchangeSourceRetired result) result])]
    [counts (source.source-counts (& driver.attempt))]
    (close-source-driver driver)
    (HttpExchangeSourceReport counts close)))

;: Close an attempt before admission and preserve its counters and close result.
(define (retire-unadmitted-source [attempt : (source.HttpBodySource input)]) : HttpExchangeSourceReport
  (let
    [close (source.poison-body-source! (&mut attempt))]
    [counts (source.source-counts (& attempt))]
    (source.cleanup-body-source attempt)
    (HttpExchangeSourceReport counts close)))

;: Retire the source on preflight failure and give the caller its idle connection.
(define (reject-source
  [connection : HttpExchangeConnection]
  [attempt : (source.HttpBodySource input)]
  [reason : HttpExchangeRejection]) : (HttpExchangeSourceStart input)
  (HttpExchangeSourceRejected
    reason
    (retire-unadmitted-source attempt)
    connection))

;: Match the initial encoder built from the serialized wire plan. A chunked
;: encoder can only come from a plan with explicit HTTP/1.1 authorization.
(define (source-matches-upload?
  [descriptor : (& (source.HttpBodyDescriptor input))]
  [encoder : (& encode.HttpRequestBodyEncoder)]) : bool
  (match (& descriptor.framing)
    [(HttpBodyNone)
      (match (& encoder.mode)
        [(HttpRequestBodyNoBody) true]
        [_ false])]
    [(HttpBodyExact expected)
      (match (& encoder.mode)
        [(HttpRequestBodyFixedRemaining actual) (= expected actual)]
        [_ false])]
    [(HttpBodyChunked _ names)
      (match (& encoder.mode)
        [(HttpRequestBodyChunkedOpen)
          (source.body-name-sets-eq? names (& encoder.declared))]
        [_ false])]))

;: Adopt a fresh source for a checked upload before the transport is touched.
(define (begin-prepared-source
  [connection : HttpExchangeConnection]
  [request : HttpPreparedExchange]
  [attempt : (source.HttpBodySource input)]) : (HttpExchangeSourceStart input)
  (let
    [descriptor (source.source-descriptor (& attempt))]
    [capacity : i64
      (match (& request.upload)
        [(ExchangeUploading upload)
          (if (and
            (source.source-fresh? (& attempt))
            (source.body-descriptor-valid? (& descriptor))
            (source-matches-upload? (& descriptor) (& upload.encoder)))
            (math.i64-min
              descriptor.limits.max-fill-bytes
              (math.i64-max
                1
                (math.i64-min 65536 upload.encoder.limits.max-input-bytes)))
            0)]
        [_ 0])]
    (if (> capacity 0)
      (HttpExchangeSourceStarted
        (HttpExchangeSourcePending
          (begin-prepared connection request)
          (HttpExchangeSourceDriver
            attempt
            (byte_buf.from-array (__tl_make-array u8 capacity))
            0
            (ExchangeSourceLive))))
      (reject-source connection attempt (HttpExchangeInvalidSource)))))

;: Start a source-driven upload over an idle connection. Request framing still
;: comes from the explicit intent and checked headers.
(define (exchange-start-source
  [connection : HttpExchangeConnection]
  [method : http.HttpMethod]
  [target : http.HttpRequestTarget]
  [headers : http.HttpHeaders]
  [limits : HttpExchangeLimits]
  [trailer-policy : policy.HttpTrailerPolicy]
  [intent : http.HttpRequestBodyIntent]
  [upload-limits : encode.HttpRequestBodyLimits]
  [attempt : (source.HttpBodySource input)]) : (HttpExchangeSourceStart input)
  (match (prepare-request
    method
    target
    headers
    limits
    trailer-policy
    (ExchangeUpload intent upload-limits))
    [(HttpPrepared prepared)
      (begin-prepared-source connection prepared attempt)]
    [(HttpPreparationRejected reason) (reject-source connection attempt reason)]))

;: Inspect producer work and wire progress independently between steps.
(define (exchange-source-counts
  [pending : (& (HttpExchangeSourcePending input))]) : source.HttpBodySourceCounts
  (source.source-counts (& pending.driver.attempt)))

;: Inspect encoder and transport progress without touching the source or transport.
(define (exchange-source-wire-counts
  [pending : (& (HttpExchangeSourcePending input))]) : HttpExchangeCounts
  (exchange-head-counts (& pending.pending)))

;: Inspect all progress recorded before the next head or upload step.
(define (exchange-head-counts [pending : (& HttpExchangePending)]) : HttpExchangeCounts
  (copy-exchange-counts (& pending.cursor.counts)))

;: True once explicit finish was accepted; its terminal frame may still be pending.
(define (exchange-upload-finish-accepted? [pending : (& HttpExchangePending)]) : bool
  (match (& pending.cursor.upload.state)
    [(ExchangeUploading upload)
      (match (& upload.encoder.state)
        [(HttpRequestBodyComplete) true]
        [_ false])]
    [(ExchangeUploadComplete) true]
    [(ExchangeNoUpload) false]))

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

;: Check that the adapter returned a positive count within the offered range.
(define (valid-progress? [count : i64] [offered : i64]) : bool
  (and (> count 0) (<= count offered)))

;: Translate a portable socket error kind into an exchange I/O outcome.
(define (net-error-to-exchange-io [kind : net.NetErrorKind]) : HttpExchangeIo
  (match kind
    [(WouldBlock) (HttpExchangeWouldBlock)]
    [(Interrupted) (HttpExchangeWouldBlock)]
    [(TimedOut) (HttpExchangeTerminal (body.HttpBodyTimeout))]
    [(Canceled) (HttpExchangeTerminal (body.HttpBodyCancelled))]
    [(or (ConnectionReset) (BrokenPipe) (PeerClosed))
      (HttpExchangeTerminal (body.HttpBodyReset))]
    [_ (HttpExchangeTerminal (body.HttpBodyIoFailure))]))

;: Strictly map a socket I/O result for an offered byte view.
;: Zero, negative, out-of-range, truncated, or invalid EOF progress is rejected.
(define (exchange-map-net-io
  [result : net.NetIoResult]
  [offered : i64]
  [reading? : bool]) : HttpExchangeIo
  (match result.status
    [(Err failure) (net-error-to-exchange-io failure.kind)]
    [(Ok)
      (cond
        [(and reading? result.eof?)
          (if (and (= result.count 0) (not result.truncated?))
            (HttpExchangeTerminal (body.HttpBodyOrderlyEof))
            (HttpExchangeTerminal (body.HttpBodyIoFailure)))]
        [(or result.eof? result.truncated?)
          (HttpExchangeTerminal (body.HttpBodyIoFailure))]
        [(valid-progress? result.count offered)
          (HttpExchangeProgress result.count)]
        [else (HttpExchangeTerminal (body.HttpBodyIoFailure))])]))

;: Translate a TLS stream failure into the terminal signal used by the body
;: decoder. EOF without close_notify is an incomplete close; any alert or
;: verification failure is an alert.
(define (tls-error-signal [error : tls.TlsError]) : body.HttpBodyTerminalSignal
  (match error
    [(Truncated) (body.HttpBodyTlsIncompleteClose)]
    [(or (PeerFailure _) (ProtocolFailure _) (VersionRefused)
         (CertificateRejected _))
      (body.HttpBodyTlsAlert)]
    [(TimedOut) (body.HttpBodyTimeout)]
    [(Canceled) (body.HttpBodyCancelled)]
    [(TransportFailure kind)
      (match kind
        [(or (ConnectionReset) (BrokenPipe) (PeerClosed)) (body.HttpBodyReset)]
        [_ (body.HttpBodyIoFailure)])]
    [_ (body.HttpBodyIoFailure)]))

;: Strictly map one TLS transfer outcome for an offered byte view. TLS
;: close_notify is the authenticated end of the stream. A TLS stream reports
;: an exhausted work budget as `TlsWouldBlock`: that is a retry only when the
;: exchange chose the budget (`sliced?`, a probe or duplex slice); under the
;: caller's phase budget it is a failure, as for TCP.
(define (exchange-map-tls-io [io : tls.TlsIo] [offered : i64] [sliced? : bool]) : HttpExchangeIo
  (match io
    [(TlsProgress count)
      (if (valid-progress? count offered)
        (HttpExchangeProgress count)
        (HttpExchangeTerminal (body.HttpBodyIoFailure)))]
    [(TlsWouldBlock)
      (if sliced?
        (HttpExchangeWouldBlock)
        (HttpExchangeTerminal (body.HttpBodyIoFailure)))]
    [(TlsEnd) (HttpExchangeTerminal (body.HttpBodyTlsCloseNotify))]
    [(TlsFailed error) (HttpExchangeTerminal (tls-error-signal error))]))

;: Maximum socket work units per duplex upload write slice before yielding to response probing.
(define duplex-write-work-slice : i64
  3)

;: Whether an upload body is still actively being transmitted on this exchange.
(define (upload-active? [state : (& HttpExchangeUploadState)]) : bool
  (match state
    [(ExchangeUploading _) true]
    [_ false]))

;: Pair one transport I/O result with the moved-back adapter owner.
(defstruct HttpExchangeAdapterIo
  (:cleanup close-adapter-io)
  (io HttpExchangeIo)
  (adapter HttpExchangeAdapter (:owned)))

;: Offer the receive buffer to the adapter for one bounded read.
;: During an active upload, TCP streams probe with a single work unit under the
;: active limits so cancel, clock, and deadline checks run without waiting.
(define (exchange-read-once!
  [adapter : HttpExchangeAdapter]
  [receive : (&mut receive HttpExchangeReceive)]
  [probe? : bool]) : HttpExchangeAdapterIo
  (let
    [buf (byte_buf.as-mut-bytes (&mut receive.storage))]
    [offered : i64 (byte_buf.bytes-mut-length buf)]
    [limits adapter.limits]
    [transport adapter.transport]
    (match adapter.stream
      [(ExchangeCallbackStream cb)
        (let
          [io (cb.read cb.handle.context buf)]
          (HttpExchangeAdapterIo
            io
            (HttpExchangeAdapter (ExchangeCallbackStream cb) limits transport)))]
      [(ExchangeTcpStream tcp)
        (let
          [io : HttpExchangeIo
            (if (and probe? (> limits.work 0))
              (let
                [probe-limits : net.NetLimits
                  (net.NetLimits limits.deadline limits.canceled 1)]
                [result : net.NetIoResult
                  (net.tcp-stream-read!
                    (&mut tcp.stream)
                    buf
                    0
                    offered
                    probe-limits)]
                (match result.status
                  [(Err failure)
                    (match failure.kind
                      [(WorkExhausted) (HttpExchangeWouldBlock)]
                      [_ (exchange-map-net-io result offered true)])]
                  [(Ok) (exchange-map-net-io result offered true)]))
              (exchange-map-net-io
                (net.tcp-stream-read! (&mut tcp.stream) buf 0 offered limits)
                offered
                true))]
          (HttpExchangeAdapterIo
            io
            (HttpExchangeAdapter (ExchangeTcpStream tcp) limits transport)))]
      [(ExchangeTlsStream secure)
        (let
          [sliced? : bool (and probe? (> limits.work 0))]
          [step-limits : net.NetLimits
            (if sliced?
              (net.NetLimits limits.deadline limits.canceled 1)
              limits)]
          (match (tls.read secure.stream buf step-limits)
            [(tls.TlsStreamIo io next)
              (set! secure.stream next)
              (HttpExchangeAdapterIo
                (exchange-map-tls-io io offered sliced?)
                (HttpExchangeAdapter
                  (ExchangeTlsStream secure)
                  limits
                  transport))]))])))

;: Write one bounded segment to the adapter. Upload writes use a short duplex
;: slice so full send buffers yield HttpExchangeDuplex and allow early-response probing.
(define (exchange-write-once!
  [adapter : HttpExchangeAdapter]
  [view : (& bytes)]
  [duplex? : bool]) : HttpExchangeAdapterIo
  (let
    [offered : i64 (byte_buf.bytes-length view)]
    [limits adapter.limits]
    [transport adapter.transport]
    (match adapter.stream
      [(ExchangeCallbackStream cb)
        (let
          [io (cb.write cb.handle.context view)]
          (HttpExchangeAdapterIo
            io
            (HttpExchangeAdapter (ExchangeCallbackStream cb) limits transport)))]
      [(ExchangeTcpStream tcp)
        (let
          [io : HttpExchangeIo
            (if (and duplex? (> limits.work 0))
              (let
                [slice-work : i64
                  (if (< limits.work duplex-write-work-slice)
                    limits.work
                    duplex-write-work-slice)]
                [slice-limits : net.NetLimits
                  (net.NetLimits limits.deadline limits.canceled slice-work)]
                [result : net.NetIoResult
                  (net.tcp-stream-write!
                    (&mut tcp.stream)
                    view
                    0
                    offered
                    slice-limits)]
                (match result.status
                  [(Err failure)
                    (match failure.kind
                      [(WorkExhausted) (HttpExchangeWouldBlock)]
                      [_ (exchange-map-net-io result offered false)])]
                  [(Ok) (exchange-map-net-io result offered false)]))
              (exchange-map-net-io
                (net.tcp-stream-write! (&mut tcp.stream) view 0 offered limits)
                offered
                false))]
          (HttpExchangeAdapterIo
            io
            (HttpExchangeAdapter (ExchangeTcpStream tcp) limits transport)))]
      [(ExchangeTlsStream secure)
        (let
          [sliced? : bool (and duplex? (> limits.work 0))]
          [step-limits : net.NetLimits
            (if sliced?
              (net.NetLimits
                limits.deadline
                limits.canceled
                (if (< limits.work duplex-write-work-slice)
                  limits.work
                  duplex-write-work-slice))
              limits)]
          (match (tls.write secure.stream view step-limits)
            [(tls.TlsStreamIo io next)
              (set! secure.stream next)
              (HttpExchangeAdapterIo
                (exchange-map-tls-io io offered sliced?)
                (HttpExchangeAdapter
                  (ExchangeTlsStream secure)
                  limits
                  transport))]))])))

;: Where a sensitive request head is written: an idle connection, or the
;: connection a source-driven exchange owns before its head is sent.
(defenum HttpSecretSink
  (:lifetimes input)
  (:cleanup close-secret-sink)
  (SecretSinkIdle HttpExchangeConnection (:owned))
  (SecretSinkUpload (HttpExchangeSourcePending input) (:owned)))

;: One sensitive write result with the moved-back sink.
(defstruct HttpSecretSinkIo
  (:lifetimes input)
  (:cleanup close-secret-sink-io)
  (io HttpExchangeIo)
  (sink (HttpSecretSink input) (:owned)))

;: A callback transport could read a view handed to its write.
(define (callback-sink? [sink : (& s (HttpSecretSink input))]) : bool
  (let
    [stream : (& s HttpExchangeStream)
      (match sink
        [(SecretSinkIdle connection) (& connection.adapter.stream)]
        [(SecretSinkUpload source)
          (& source.pending.cursor.connection.adapter.stream)])]
    (match stream
      [(ExchangeCallbackStream _) true]
      [_ false])))

;: Write one checked range of a sensitive request head to the TCP or TLS
;: connection of `sink` with a single bounded transport call. The caller
;: attests that the connection was opened for the destination the head was
;: framed for and, for an upload, that no head byte has been sent yet.
;: `secret.bytes-read-pointer` checks the owner's liveness, generation and
;: range. The view of that range is bound to a local witness and lives only
;: for this call; the result borrows nothing. TCP hands the bytes to the
;: kernel, and TLS seals them through a record scratch buffer that it wipes.
;: A callback transport could read the view, so it receives nothing.
(unsafe
  (define (write-secret-once!
    [sink : (HttpSecretSink input)]
    [frame : (& secret.SecretBytes)]
    [offset : i64]
    [count : i64]) : (HttpSecretSinkIo input)
    (when
      (callback-sink? (& sink))
      (return
        (HttpSecretSinkIo (HttpExchangeTerminal (body.HttpBodyIoFailure)) sink)))
    (match (unsafe
      (secret.bytes-read-pointer frame offset count))
      [(SecretReadOk data)
        (let
          [witness : String ""]
          [view : (& witness bytes)
            (unsafe
              (byte_buf.tl_bytes_view_from_str_parts data count (& witness)))]
          (match sink
            [(SecretSinkIdle connection)
              (let
                [step (exchange-write-once! connection.adapter view false)]
                (HttpSecretSinkIo
                  step.io
                  (SecretSinkIdle (HttpExchangeConnection step.adapter))))]
            [(SecretSinkUpload source)
              (let
                [driver source.driver]
                [cursor source.pending.cursor]
                [step
                  (exchange-write-once! cursor.connection.adapter view false)]
                (HttpSecretSinkIo
                  step.io
                  (SecretSinkUpload
                    (HttpExchangeSourcePending
                      (HttpExchangePending
                        (HttpExchangeHeadCursor
                          cursor.identity
                          cursor.request-plan
                          (HttpExchangeConnection step.adapter)
                          cursor.state
                          cursor.upload
                          cursor.probe-upload
                          cursor.receive
                          cursor.limits
                          cursor.method
                          cursor.trailer-policy
                          cursor.close-requested
                          cursor.informational
                          cursor.counts))
                      driver))))]))]
      [_
        (HttpSecretSinkIo (HttpExchangeTerminal (body.HttpBodyIoFailure)) sink)])))

;: Construct the decoder selected by the checked head and prepare trailer handling for chunked bodies.
(define (new-exchange-decoder
  [limits : HttpExchangeLimits]
  [transport : body.HttpBodyTransport]
  [plan : http.HttpResponseBodyPlan]
  [trailer-names : (& http.HttpHeaderNameSet)]
  [trailer-policy : (& policy.HttpTrailerPolicy)]) : HttpExchangeDecoderResult
  (let
    [result : body.HttpBodyDecoderNewResult
      (match plan
        [(HttpResponsePlanChunked)
          (match (trailer.response-trailer-parser-new
            limits.trailer
            (policy.clone-http-trailer-policy trailer-policy)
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
      (when
        (match (& pending.upload.state)
          [(ExchangeUploading _) true]
          [_ false])
        (set! pending.close-requested true))
      (close-active-upload pending.upload)
      (match (new-exchange-decoder
        pending.limits
        pending.connection.adapter.transport
        response.body-plan
        (& response.trailer-names)
        (& pending.trailer-policy))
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
                  pending.identity
                  pending.request-plan
                  (source.HttpBodyIndependentAttempt)
                  pending.trailer-policy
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
    [io-step
      (exchange-write-once!
        pending.connection.adapter
        (byte_buf.bytes-slice-view
          (byte_buf.as-bytes (& request))
          offset
          offered)
        false)]
    [io io-step.io]
    [pending
      (HttpExchangeHeadCursor
        pending.identity
        pending.request-plan
        (HttpExchangeConnection io-step.adapter)
        pending.state
        pending.upload
        pending.probe-upload
        pending.receive
        pending.limits
        pending.method
        pending.trailer-policy
        pending.close-requested
        pending.informational
        pending.counts)]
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

;: Distinguish a caller action from a poll of the transport.
(define (upload-has-input? [input : (HttpExchangeUploadInput input)]) : bool
  (match input
    [(HttpExchangeUploadPoll) false]
    [_ true]))

;: Check whether upload can advance after a blocked read.
(define (upload-work? [upload : (& HttpExchangeUpload)] [has-input : bool]) : bool
  (or (< upload.offset upload.frame.len) has-input))

;: After a blocked read, give the next step one chance to stage or write a frame.
(define (head-read-interest!
  [pending : (&mut HttpExchangeHeadCursor)]
  [has-input : bool]) : HttpExchangeInterest
  (match (& pending.upload.state)
    [(ExchangeUploading upload)
      (if (upload-work? upload has-input)
        (begin
          (set! pending.probe-upload false)
          (HttpExchangeAdvance))
        (HttpExchangeUploadInput))]
    [_ (HttpExchangeReadable)]))

;: Report whether encoding input or finish failed before any write.
(defenum HttpExchangeStageResult
  (:must-use)
  (ExchangeStageOk)
  (ExchangeStageSourceEnd)
  (ExchangeStageEncoderErr encode.HttpRequestBodyError)
  (ExchangeStageSourceErr source.HttpBodySourceError))

;: Copy the encoder's temporary frame into the connection's reusable buffer.
;: The scoped arena is reclaimed after each encoder call.
(define (stage-upload!
  [upload : (&mut HttpExchangeUpload)]
  [input : (HttpExchangeUploadInput input)]
  [rules : (& policy.HttpTrailerPolicy)]) : HttpExchangeStageResult
  (with-scratch
    (let
      [step : encode.HttpRequestBodyStep
        (match input
          [(HttpExchangeUploadPush data)
            (encode.request-body-push (&mut upload.encoder) data)]
          [(HttpExchangeUploadFinish trailers)
            (encode.request-body-finish (&mut upload.encoder) trailers rules)]
          [(HttpExchangeUploadPoll) (encode.HttpRequestBodyNoFrame)])]
      (match step
        [(HttpRequestBodyErr error) (ExchangeStageEncoderErr error)]
        [(HttpRequestBodyNoFrame) (ExchangeStageOk)]
        [(HttpRequestBodyFrame consumed frame)
          (set! upload.offset 0)
          (set! upload.payload-length consumed)
          (set!
            upload.payload-start
            (match (& upload.encoder.mode)
              [(HttpRequestBodyChunkedOpen)
                (+ (encode.request-body-hex-width consumed) 2)]
              [_ 0]))
          (for [index (iterator.range 0 frame.len)]
            (set!
              (array-ref upload.frame.slots index)
              (byte_buf.ref (& frame) index)))
          (set! upload.frame.len frame.len)
          (source.body-wipe! (byte_buf.as-mut-bytes (&mut frame)))
          (ExchangeStageOk)]))))

;: Select caller-pushed input or borrow the source driver for one exchange step.
(defenum HttpExchangeDriveInput
  (:lifetimes step input)
  (ExchangePushed (HttpExchangeUploadInput step))
  (ExchangeDriven
    (&mut step (HttpExchangeSourceDriver input))
    source.HttpBodyCancellation))

;: Determine whether a blocked response probe can yield to upload staging.
(define (drive-has-input? [input : (& (HttpExchangeDriveInput step input))]) : bool
  (match input
    [(ExchangePushed pushed) (upload-has-input? pushed)]
    [(ExchangeDriven _ _) true]))

;: Finalize only when the encoder can accept finish in this step. The
;: validated ordered fields stay alive through encoding into the terminal frame.
(define (finish-source!
  [upload : (&mut HttpExchangeUpload)]
  [driver : (&mut (HttpExchangeSourceDriver input))]
  [rules : (& policy.HttpTrailerPolicy)]
  [cancel : source.HttpBodyCancellation]) : HttpExchangeStageResult
  (match (source.body-finish! (&mut driver.attempt) rules cancel)
    [(HttpBodyFinishErr error close)
      (set! driver.close (ExchangeSourceRetired close))
      (ExchangeStageSourceErr error)]
    [(HttpBodyFinished trailers close)
      (set! driver.close (ExchangeSourceRetired close))
      (let
        [staged
          (stage-upload!
            upload
            (HttpExchangeUploadFinish (source.body-trailer-fields (& trailers)))
            rules)]
        (source.wipe-body-trailers! (&mut trailers))
        staged)]))

;: Called only on an empty frame, following a response probe. Retain the
;: unconsumed suffix across partial encoder pushes and writes.
(define (stage-source!
  [upload : (&mut HttpExchangeUpload)]
  [driver : (&mut (HttpExchangeSourceDriver input))]
  [rules : (& policy.HttpTrailerPolicy)]
  [cancel : source.HttpBodyCancellation]) : HttpExchangeStageResult
  (when
    (source.source-awaits-finish? (& driver.attempt))
    (return (finish-source! upload driver rules cancel)))
  (let
    [counts (source.source-counts (& driver.attempt))]
    [remaining : i64 (- counts.produced upload.encoder.progress.payload-bytes)]
    (when
      (= remaining 0)
      (source.body-wipe!
        (byte_buf.bytes-mut-slice-view
          (byte_buf.as-mut-bytes (&mut driver.staging))
          0
          driver.size))
      (match (source.body-fill!
        (&mut driver.attempt)
        (byte_buf.as-mut-bytes (&mut driver.staging))
        cancel)
        [(HttpBodyFillOk size)
          (set! driver.size size)
          (set! remaining size)]
        [(HttpBodyFillErr error close)
          (set! driver.close (ExchangeSourceRetired close))
          (return (ExchangeStageSourceErr error))]
        [(HttpBodyFillEnd) (return (ExchangeStageSourceEnd))]))
    (stage-upload!
      upload
      (HttpExchangeUploadPush
        (byte_buf.bytes-slice-view
          (byte_buf.as-bytes (& driver.staging))
          (- driver.size remaining)
          remaining))
      rules)))

;: Finalize one upload step after staging or writing its current frame.
(define (finish-upload-step
  [pending : HttpExchangeHeadCursor]
  [upload : HttpExchangeUpload]
  [interest : HttpExchangeInterest]) : HttpExchangeHeadStep
  (when
    (= upload.offset upload.frame.len)
    (source.body-wipe! (byte_buf.as-mut-bytes (&mut upload.frame)))
    (set! upload.offset 0)
    (set! upload.frame.len 0))
  (set!
    pending.upload.state
    (if (and
      (= upload.frame.len 0)
      (match (& upload.encoder.state)
        [(HttpRequestBodyComplete) true]
        [_ false]))
      (ExchangeUploadComplete)
      (ExchangeUploading upload)))
  (HttpExchangeHeadPending interest (HttpExchangePending pending)))

;: Offer one bounded segment and count its intersection with the payload interval.
(define (send-upload-step
  [pending : HttpExchangeHeadCursor]
  [upload : HttpExchangeUpload]
  [input : (HttpExchangeDriveInput step input)]) : HttpExchangeHeadStep
  (let
    [phase : HttpExchangePhase (HttpExchangeRequestBody)]
    (set! pending.probe-upload true)
    (if (< upload.offset upload.frame.len)
      (let
        [offered : i64
          (math.i64-min
            (- upload.frame.len upload.offset)
            pending.limits.io-bytes)]
        [io-step
          (exchange-write-once!
            pending.connection.adapter
            (byte_buf.bytes-slice-view
              (byte_buf.as-bytes (& upload.frame))
              upload.offset
              offered)
            true)]
        [io io-step.io]
        [next-pending
          (HttpExchangeHeadCursor
            pending.identity
            pending.request-plan
            (HttpExchangeConnection io-step.adapter)
            pending.state
            pending.upload
            pending.probe-upload
            pending.receive
            pending.limits
            pending.method
            pending.trailer-policy
            pending.close-requested
            pending.informational
            pending.counts)]
        (match io
          [(HttpExchangeTerminal signal)
            (wipe-upload-buffer upload.frame)
            (fail-head next-pending phase (HttpExchangeTransport signal) false)]
          [(HttpExchangeWouldBlock)
            (finish-upload-step next-pending upload (HttpExchangeDuplex))]
          [(HttpExchangeProgress count)
            (if (not (valid-progress? count offered))
              (begin
                (wipe-upload-buffer upload.frame)
                (fail-head
                  next-pending
                  phase
                  (HttpExchangeInvalidIoCount count offered)
                  true))
              (let
                [payload-offset : i64 (- upload.offset upload.payload-start)]
                [accepted : i64
                  (-
                    (math.i64-clamp
                      (+ payload-offset count)
                      0
                      upload.payload-length)
                    (math.i64-clamp payload-offset 0 upload.payload-length))]
                (set! upload.offset (+ upload.offset count))
                (set!
                  next-pending.counts.request-body-accepted
                  (+ next-pending.counts.request-body-accepted count))
                (set!
                  next-pending.counts.request-payload-accepted
                  (+ next-pending.counts.request-payload-accepted accepted))
                (finish-upload-step next-pending upload (HttpExchangeAdvance))))]))
      (match (match input
        [(ExchangePushed pushed)
          (stage-upload! (&mut upload) pushed (& pending.trailer-policy))]
        [(ExchangeDriven driver cancel)
          (stage-source! (&mut upload) driver (& pending.trailer-policy) cancel)])
        [(ExchangeStageEncoderErr error)
          (wipe-upload-buffer upload.frame)
          (fail-head pending phase (HttpExchangeRequestBodyError error) false)]
        [(ExchangeStageSourceErr error)
          (wipe-upload-buffer upload.frame)
          (fail-head pending phase (HttpExchangeSourceError error) false)]
        [(ExchangeStageSourceEnd)
          ;; The response probe already allowed staging. Finalize on the
          ;; next step under fresh control, with no intervening I/O.
          (set! pending.probe-upload false)
          (finish-upload-step pending upload (HttpExchangeAdvance))]
        [(ExchangeStageOk)
          (set!
            pending.counts.request-payload-consumed
            upload.encoder.progress.payload-bytes)
          (finish-upload-step pending upload (HttpExchangeAdvance))]))))

;: Feed buffered bytes to the response-head parser.
(define (parse-buffered-head
  [pending : HttpExchangeHeadCursor]
  [parser : head.HttpResponseParser]) : HttpExchangeHeadStep
  (let
    [phase : HttpExchangePhase (HttpExchangeResponseHead)]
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
        (fail-head pending phase (HttpExchangeHeadError error) false)])))

;: Feed available bytes to the head parser and retain the suffix for the next phase.
(define (receive-head-step
  [pending : HttpExchangeHeadCursor]
  [parser : head.HttpResponseParser]
  [has-input : bool]) : HttpExchangeHeadStep
  (if (< pending.receive.start pending.receive.end)
    (parse-buffered-head pending parser)
    (let
      [phase : HttpExchangePhase (HttpExchangeResponseHead)]
      [capacity : i64 pending.limits.io-bytes]
      [probe? : bool (upload-active? (& pending.upload.state))]
      [receive : HttpExchangeReceive pending.receive]
      [io-step
        (exchange-read-once! pending.connection.adapter (&mut receive) probe?)]
      [io io-step.io]
      [next-pending
        (HttpExchangeHeadCursor
          pending.identity
          pending.request-plan
          (HttpExchangeConnection io-step.adapter)
          pending.state
          pending.upload
          pending.probe-upload
          receive
          pending.limits
          pending.method
          pending.trailer-policy
          pending.close-requested
          pending.informational
          pending.counts)]
      (match io
        [(HttpExchangeTerminal signal)
          (fail-head next-pending phase (HttpExchangeTransport signal) false)]
        [(HttpExchangeWouldBlock)
          (set! next-pending.state (HttpExchangeReceiving parser))
          (let
            [interest (head-read-interest! (&mut next-pending) has-input)]
            (HttpExchangeHeadPending
              interest
              (HttpExchangePending next-pending)))]
        [(HttpExchangeProgress count)
          (if (not (valid-progress? count capacity))
            (fail-head
              next-pending
              phase
              (HttpExchangeInvalidIoCount count capacity)
              false)
            (begin
              (set! next-pending.receive.start 0)
              (set! next-pending.receive.end count)
              (parse-buffered-head next-pending parser)))]))))

;: Dispatch a single send or receive step under the caller's deadline and cancellation decision.
(define (drive-head
  [pending : HttpExchangeHeadCursor]
  [control : HttpExchangeControl]
  [input : (HttpExchangeDriveInput step input)]) : HttpExchangeHeadStep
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
      (let
        [has-input : bool (drive-has-input? (& input))]
        (match control
          [(HttpExchangeContinue)
            (when
              (and
                (not pending.probe-upload)
                (= pending.receive.start pending.receive.end))
              (match (& pending.upload.state)
                [(ExchangeUploading upload)
                  (when
                    (upload-work? upload has-input)
                    (match (replace! pending.upload.state (ExchangeNoUpload))
                      [(ExchangeUploading live)
                        (set! pending.state (HttpExchangeReceiving parser))
                        (return (send-upload-step pending live input))]
                      [_ unit]))]
                [_ unit]))
            (set! pending.probe-upload true)
            (receive-head-step pending parser has-input)]
          [_
            (let
              [phase : HttpExchangePhase
                (match (& pending.upload.state)
                  [(ExchangeUploading _) (HttpExchangeRequestBody)]
                  [_ (HttpExchangeResponseHead)])]
              (fail-head
                pending
                phase
                (HttpExchangeTransport (interruption control))
                false))]))]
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
  (drive-head pending.cursor control (ExchangePushed (HttpExchangeUploadPoll))))

;: Advance an upload and its response head. Input may be deferred while a
;: frame is staged or a response is readable. Compare the counts after each
;: step before advancing payload input. Stop presenting finish once accepted.
(define (exchange-upload-step
  [pending : HttpExchangePending]
  [control : HttpExchangeControl]
  [input : (HttpExchangeUploadInput input)]) : HttpExchangeHeadStep
  (when
    (and
      (upload-has-input? input)
      (or
        (exchange-upload-finish-accepted? (& pending))
        (match (& pending.cursor.upload.state)
          [(ExchangeNoUpload) true]
          [_ false])))
    (return
      (fail-head
        pending.cursor
        (HttpExchangeRequestBody)
        (HttpExchangeUnexpectedUploadInput)
        false)))
  (drive-head pending.cursor control (ExchangePushed input)))

;: Return the live owner for another step or retire its source before returning a terminal result.
(define (continue-source
  [step : HttpExchangeHeadStep]
  [driver : (HttpExchangeSourceDriver input)]) : (HttpExchangeSourceStep input)
  (match step
    [(HttpExchangeHeadPending interest next)
      (HttpExchangeSourcePendingStep
        interest
        (HttpExchangeSourcePending next driver))]
    [(HttpExchangeInformational head next)
      (HttpExchangeSourceInformational
        head
        (HttpExchangeSourcePending next driver))]
    [(HttpExchangeResponse stream)
      (set!
        stream.cursor.source-origin
        (source.body-source-origin (& driver.attempt)))
      (HttpExchangeSourceResponse stream (retire-source driver))]
    [(HttpExchangeHeadFailed error)
      (HttpExchangeSourceFailed error (retire-source driver))]))

;: Drive one step under the caller's control decision, polling live cancellation
;: before and after fill or finalization. Live cancellation reports HttpBodyCanceled
;: as a source error. The probe must stay valid and must not reenter this exchange.
(define (exchange-source-step-with-cancellation
  [pending : (HttpExchangeSourcePending input)]
  [control : HttpExchangeControl]
  [cancel : source.HttpBodyCancellation]) : (HttpExchangeSourceStep input)
  (let
    [driver pending.driver]
    [step
      (drive-head
        pending.pending.cursor
        control
        (ExchangeDriven (&mut driver) cancel))]
    (continue-source step driver)))

;: Drive at most one bounded transport call or producer staging operation.
;: A producer's EOF and finalization consume separate steps under caller control.
(define (exchange-source-step
  [pending : (HttpExchangeSourcePending input)]
  [control : HttpExchangeControl]) : (HttpExchangeSourceStep input)
  (exchange-source-step-with-cancellation
    pending
    control
    (source.body-cancellation false)))

;: Same transport attestation as receive-after-send. The caller must attest
;: that the exact pending request head, including any checked sensitive field,
;: was fully accepted on this connection before the first source step.
(unsafe
  (define (receive-after-source-send
    [pending : (HttpExchangeSourcePending input)]
    [accepted : i64]) : (HttpExchangeSourceStep input)
    (continue-source
      (unsafe
        (receive-after-send pending.pending accepted))
      pending.driver)))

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

;: Feed buffered response-body bytes into the active decoder.
(define (feed-buffered-body
  [stream : HttpExchangeBodyCursor]
  [output : (&mut bytes)]
  [output-capacity : i64]) : HttpExchangeBodyStep
  (let
    [available : i64 (- stream.receive.end stream.receive.start)]
    [offered : i64
      (if (= output-capacity 0)
        1
        (math.i64-min available output-capacity))]
    (feed-body stream output offered)))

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
    (if (< stream.receive.start stream.receive.end)
      (feed-buffered-body stream output output-capacity)
      (let
        [capacity : i64 (byte_buf.len (& stream.receive.storage))]
        [receive : HttpExchangeReceive stream.receive]
        [io-step
          (exchange-read-once! stream.connection.adapter (&mut receive) false)]
        [io io-step.io]
        [next-stream
          (HttpExchangeBodyCursor
            stream.identity
            stream.request-plan
            stream.source-origin
            stream.trailer-policy
            (HttpExchangeConnection io-step.adapter)
            stream.head
            stream.decoder
            receive
            stream.close-requested
            stream.counts)]
        (match io
          [(HttpExchangeTerminal signal) (finish-body next-stream signal)]
          [(HttpExchangeWouldBlock)
            (HttpExchangeBodyPending
              (HttpExchangeReadable)
              (HttpExchangeBody next-stream))]
          [(HttpExchangeProgress count)
            (if (not (valid-progress? count capacity))
              (fail-body
                next-stream.connection
                (HttpExchangeInvalidIoCount count capacity)
                next-stream.counts)
              (begin
                (set! next-stream.receive.start 0)
                (set! next-stream.receive.end count)
                (feed-buffered-body next-stream output output-capacity)))])))))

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