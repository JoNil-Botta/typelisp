;# Opt-in bounded collection of an HTTP/1.1 exchange response.
;#
;# From a checkout, use `--stdlib-root stdlib` to resolve this module.
;# Installed-compiler packaging is tracked in #10405.
;#
;# Call collect-limit before moving the response from exchange-head-step.
;# Pass the head and its body together to collect-start. For each
;# HttpCollectPending, follow its exchange interest and call collect-step
;# with HttpExchangeContinue on readiness or HttpExchangeCancel /
;# HttpExchangeTimeout on interruption. Explicitly abandon the pending
;# collector if the caller stops driving it.
;#
;# HttpCollectComplete returns the original checked head, raw bytes and
;# completion metadata (including separate ordered trailers). Only its
;# exchange disposition can provide a reusable connection.
;#
;# Collection makes one body allocation in the active arena, using the
;# validated fixed length when known and the caller's cap otherwise.
;# A failure discards the partial result. Arena storage is reclaimed by
;# the enclosing arena, and allocator out-of-memory is process-fatal.
;#
;# ```typelisp
;# (import stdlib.net.http_collect)
;# (import stdlib.net.http_exchange)
;# (import stdlib.net.http_types)
;# (define (start-validated-collection
;#   [head : http_types.HttpResponseHead]
;#   [stream : http_exchange.HttpExchangeBody]
;#   [limit : http_collect.HttpCollectLimit]) : http_collect.HttpCollectStep
;#   (http_collect.collect-start head stream limit))
;#
;# (define (main) : i64
;#   (match (http_collect.collect-limit 4096)
;#     [(HttpCollectLimitOk limit)
;#       (if (= (http_collect.collect-limit-bytes (& limit)) 4096) 0 1)]
;#     [(HttpCollectInvalidLimit _) 1]))
;# ```
(import stdlib.byte_buf)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_types as http)

;: Portable single-buffer ceiling in bytes.
(define (max-collect-bytes) : i64
  2147483647)

;: A validated cap that can be prepared independently of the response owner.
(defstruct HttpCollectLimit
  (bytes i64 (:opaque)))

;: The invalid input is returned for diagnostics.
(defenum HttpCollectLimitResult
  (HttpCollectLimitOk HttpCollectLimit)
  (HttpCollectInvalidLimit i64))

;: Validate a cap in the inclusive range 0 through max-collect-bytes.
(define (collect-limit [bytes : i64]) : HttpCollectLimitResult
  (if (or (< bytes 0) (> bytes (max-collect-bytes)))
    (HttpCollectInvalidLimit bytes)
    (HttpCollectLimitOk (HttpCollectLimit bytes))))

;: Maximum number of raw payload bytes permitted.
(define (collect-limit-bytes [limit : (& HttpCollectLimit)]) : i64
  limit.bytes)

;: A successful collection with the exchange's final metadata.
(defstruct HttpCollectedResponse
  (head http.HttpResponseHead)
  (bytes byte_buf.ByteBuf)
  (completion body.HttpBodyCompletion)
  (counts exchange.HttpExchangeCounts))

;: Collection failure reasons. DeclaredSize carries declared bytes and cap.
(defenum HttpCollectFailure
  (HttpCollectDeclaredSize i64 i64)
  (HttpCollectCapExceeded)
  (HttpCollectAlreadyRead i64)
  (HttpCollectInterrupted body.HttpBodyTerminalSignal)
  (HttpCollectExchangeFailure exchange.HttpExchangeFailure)
  (HttpCollectInvalidProgress))

;: The collected count excludes any excess payload and response framing bytes.
(defstruct HttpCollectError
  (phase exchange.HttpExchangePhase)
  (counts exchange.HttpExchangeCounts)
  (collected i64)
  (cause HttpCollectFailure))

;: Exclusive collector continuation and its response body owner.
(defstruct HttpCollectState
  (:cleanup collect-abandon)
  (head http.HttpResponseHead (:opaque))
  (stream exchange.HttpExchangeBody (:opaque) (:owned))
  (storage byte_buf.ByteBuf (:opaque))
  (collected i64 (:opaque)))

;: Pending runs again when its interest is satisfied. Completion transfers
;: the exchange disposition. Failure owns no open connection.
(defenum HttpCollectStep
  (:cleanup collect-drop-step)
  (HttpCollectPending exchange.HttpExchangeInterest HttpCollectState (:owned))
  (HttpCollectComplete
    HttpCollectedResponse
    exchange.HttpExchangeDisposition
    (:owned))
  (HttpCollectFailed HttpCollectError))

;: Package a body-phase failure after the exchange has been closed.
(define (collect-failure
  [counts : exchange.HttpExchangeCounts]
  [collected : i64]
  [cause : HttpCollectFailure]) : HttpCollectStep
  (HttpCollectFailed
    (HttpCollectError
      (exchange.HttpExchangeResponseBody)
      counts
      collected
      cause)))

;: Start from a checked head and its unread body. Oversize fixed bodies are
;: closed before collection allocates a body buffer or reads from the stream.
(define (collect-start
  [head : http.HttpResponseHead]
  [stream : exchange.HttpExchangeBody]
  [limit : HttpCollectLimit]) : HttpCollectStep
  (let
    [snapshot : exchange.HttpExchangeBodySnapshot
      (exchange.exchange-body-snapshot (& stream))]
    (when
      (!= snapshot.decoded 0)
      (exchange.exchange-abandon-body stream)
      (return
        (collect-failure
          snapshot.counts
          0
          (HttpCollectAlreadyRead snapshot.decoded))))
    (let
      [capacity : i64
        (match snapshot.remaining
          [(HttpBodyKnownRemaining length)
            (when
              (> length limit.bytes)
              (exchange.exchange-abandon-body stream)
              (return
                (collect-failure
                  snapshot.counts
                  0
                  (HttpCollectDeclaredSize length limit.bytes))))
            length]
          [(HttpBodyUnknownRemaining) limit.bytes])]
      [storage : byte_buf.ByteBuf
        (byte_buf.from-array (__tl_make-array u8 capacity))]
      (HttpCollectPending
        (exchange.HttpExchangeAdvance)
        (HttpCollectState head stream storage 0)))))

;: Interrupt promptly, even if the body decoder was already complete.
(define (collect-interrupt
  [state : HttpCollectState]
  [signal : body.HttpBodyTerminalSignal]) : HttpCollectStep
  (let
    [snapshot : exchange.HttpExchangeBodySnapshot
      (exchange.exchange-body-snapshot (& state.stream))]
    [collected : i64 state.collected]
    (collect-abandon state)
    (collect-failure snapshot.counts collected (HttpCollectInterrupted signal))))

;: Advance at most one exchange step, copying only into the remaining budget.
(define (collect-step
  [state : HttpCollectState]
  [control : exchange.HttpExchangeControl]) : HttpCollectStep
  (match control
    [(HttpExchangeCancel) (collect-interrupt state (body.HttpBodyCancelled))]
    [(HttpExchangeTimeout) (collect-interrupt state (body.HttpBodyTimeout))]
    [(HttpExchangeContinue)
      (let
        [remaining : i64 (- (byte_buf.len (& state.storage)) state.collected)]
        (match (exchange.exchange-body-step-bounded
          state.stream
          (byte_buf.bytes-mut-slice-view
            (byte_buf.as-mut-bytes (&mut state.storage))
            state.collected
            remaining))
          [(HttpExchangeBodyData count stream)
            (if (or (<= count 0) (> count remaining))
              (let
                [snapshot : exchange.HttpExchangeBodySnapshot
                  (exchange.exchange-body-snapshot (& stream))]
                (exchange.exchange-abandon-body stream)
                (collect-failure
                  snapshot.counts
                  state.collected
                  (HttpCollectInvalidProgress)))
              (begin
                (set! state.collected (+ state.collected count))
                (set! state.stream stream)
                (HttpCollectPending (exchange.HttpExchangeAdvance) state)))]
          [(HttpExchangeBodyPending interest stream)
            (set! state.stream stream)
            (HttpCollectPending interest state)]
          [(HttpExchangeBodyComplete completion counts disposition)
            (if (!= completion.decoded state.collected)
              (begin
                (exchange.exchange-drop-disposition disposition)
                (collect-failure
                  counts
                  state.collected
                  (HttpCollectInvalidProgress)))
              (begin
                (set! state.storage.len state.collected)
                (HttpCollectComplete
                  (HttpCollectedResponse
                    state.head
                    state.storage
                    completion
                    counts)
                  disposition)))]
          [(HttpExchangeBodyFailed error)
            (collect-failure
              error.counts
              state.collected
              (match error.cause
                [(HttpExchangeBodyCapExceeded) (HttpCollectCapExceeded)]
                [_ (HttpCollectExchangeFailure error.cause)]))]))]))