(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_collect as collect)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)
(import stdlib.test)

(define fixture-head : String
  "")
(define fixture-body : String
  "")
(define fixture-at : i64
  0)
(define fixture-fragment : i64
  1)
(define fixture-generated : i64
  0)
(define fixture-terminal-at : i64
  0)
(define fixture-block-at : i64
  -1)
(define fixture-terminal : body.HttpBodyTerminalSignal
  (body.HttpBodyOrderlyEof))
(define reads : i64
  0)
(define writes : i64
  0)
(define closes : i64
  0)

(define (script [head : String] [wire : String] [fragment : i64]) : unit
  (set! fixture-terminal-at (string-length wire))
  (set! fixture-head head)
  (set! fixture-body wire)
  (set! fixture-at 0)
  (set! fixture-fragment fragment)
  (set! fixture-generated 0)
  (set! fixture-block-at -1)
  (set! fixture-terminal (body.HttpBodyOrderlyEof))
  (set! reads 0)
  (set! writes 0)
  (set! closes 0))

(define (read-fixture [_context : i64] [output : (&mut bytes)]) : exchange.HttpExchangeIo
  (set! reads (+ reads 1))
  (let
    [head-length : i64 (string-length fixture-head)]
    [in-head? : bool (< fixture-at head-length)]
    [offset : i64
      (if in-head?
        fixture-at
        (- fixture-at head-length))]
    (when
      (and (not in-head?) (= offset fixture-block-at))
      (set! fixture-block-at -1)
      (return (exchange.HttpExchangeWouldBlock)))
    (let
      [available : i64
        (if in-head?
          (- head-length offset)
          (- fixture-terminal-at offset))]
      (when
        (= available 0)
        (return (exchange.HttpExchangeTerminal fixture-terminal)))
      (let
        [count : i64
          (math.i64-min
            (math.i64-min available fixture-fragment)
            (byte_buf.bytes-mut-length output))]
        (for [index (iterator.range 0 count)]
          (byte_buf.bytes-set!
            output
            index
            (cond
              [in-head?
                (byte_buf.bytes-ref
                  (byte_buf.str-as-bytes (& fixture-head))
                  (+ offset index))]
              [(> fixture-generated 0) (cast 255 : u8)]
              [else
                (byte_buf.bytes-ref
                  (byte_buf.str-as-bytes (& fixture-body))
                  (+ offset index))])))
        (set! fixture-at (+ fixture-at count))
        (exchange.HttpExchangeProgress count)))))

(define (write-fixture [_context : i64] [input : (& bytes)]) : exchange.HttpExchangeIo
  (set! writes (+ writes 1))
  (exchange.HttpExchangeProgress (byte_buf.bytes-length input)))

(define (close-fixture [_context : i64]) : unit
  (set! closes (+ closes 1))
  (test.assert-i64-eq closes 1 "exactly one transport close"))

(define (open-fixture [transport : body.HttpBodyTransport]) : exchange.HttpExchangeConnection
  (exchange.exchange-open
    (exchange.exchange-adapter
      0
      read-fixture
      write-fixture
      close-fixture
      transport)))

(define (allowed-trailers) : policy.HttpTrailerPolicy
  (match (policy.trailer-policy-add
    (policy.trailer-policy-empty)
    (http.HttpHeaderName (byte_buf.from-string "x-check"))
    (http.HttpHeaderSensitive)
    (policy.HttpTrailerAtMostOnce))
    [(HttpTrailerPolicyAddOk result) result]
    [_ (io.panic "trailer policy setup")]))

(define (start [connection : exchange.HttpExchangeConnection]) : exchange.HttpExchangePending
  (match (exchange.exchange-start
    connection
    (http.HttpMethod (byte_buf.from-string "GET"))
    (http.HttpRequestTarget (byte_buf.from-string "/"))
    (http.headers-append
      (http.headers-empty)
      (http.HttpHeaderField
        (http.HttpHeaderName (byte_buf.from-string "Host"))
        (http.HttpHeaderValue (byte_buf.from-string "example.test"))
        (http.HttpHeaderPublic)))
    (exchange.default-exchange-limits)
    (allowed-trailers))
    [(HttpExchangeStarted pending) pending]
    [(HttpExchangeRejected _ returned)
      (exchange.exchange-close returned)
      (io.panic "unexpected start refusal")]))

(define (limit [cap : i64]) : collect.HttpCollectLimit
  (match (collect.collect-limit cap)
    [(HttpCollectLimitOk validated) validated]
    [_ (io.panic "fixture cap rejected")]))

(define (await-response [pending : exchange.HttpExchangePending]) : exchange.HttpExchangeBody
  (match (exchange.exchange-head-step pending (exchange.HttpExchangeContinue))
    [(HttpExchangeHeadPending _ next) (await-response next)]
    [(HttpExchangeInformational _ next) (await-response next)]
    [(HttpExchangeResponse stream) stream]
    [(HttpExchangeHeadFailed _) (io.panic "unexpected head failure")]))

(define (start-collect
  [pending : exchange.HttpExchangePending]
  [cap : collect.HttpCollectLimit]) : collect.HttpCollectStep
  (collect.collect-start (await-response pending) cap))

(define (collect-plain [cap : i64]) : collect.HttpCollectStep
  (start-collect
    (start (open-fixture (body.HttpBodyPlainTransport)))
    (limit cap)))

(define (drive [step : collect.HttpCollectStep]) : collect.HttpCollectStep
  (match step
    [(HttpCollectPending _ state)
      (drive (collect.collect-step state (exchange.HttpExchangeContinue)))]
    [(HttpCollectComplete response disposition)
      (collect.HttpCollectComplete response disposition)]
    [(HttpCollectFailed error) (collect.HttpCollectFailed error)]))

(define (failed [step : collect.HttpCollectStep] [collected : i64]) : collect.HttpCollectError
  (match step
    [(HttpCollectFailed error)
      (test.assert-i64-eq
        error.collected
        collected
        "collected bytes at failure")
      (test.assert-true
        (match error.phase
          [(HttpExchangeResponseBody) true]
          [_ false])
        "body failure phase")
      (test.assert-i64-eq
        error.counts.response-head-consumed
        (string-length fixture-head)
        "failed response head byte count")
      (test.assert-i64-eq closes 1 "failure closes")
      error]
    [(HttpCollectPending _ state)
      (collect.collect-abandon state)
      (io.panic "expected failure, got pending")]
    [(HttpCollectComplete _ disposition)
      (exchange.exchange-drop-disposition disposition)
      (io.panic "expected failure, got completion")]))

(define (check-response
  [response : (& collect.HttpCollectedResponse)]
  [status : i64]
  [expected : String]) : unit
  (test.assert-i64-eq response.head.status.code status "preserved status")
  (test.assert-i64-eq
    response.head.consumed
    (string-length fixture-head)
    "preserved head")
  (test.assert-i64-eq
    response.counts.response-head-consumed
    response.head.consumed
    "head count")
  (test.assert-i64-eq
    response.counts.response-body-consumed
    response.completion.wire-consumed
    "wire count")
  (test.assert-i64-eq
    response.completion.decoded
    (string-length expected)
    "decoded count")
  (test.assert-i64-eq
    (byte_buf.len (& response.bytes))
    (string-length expected)
    "body length")
  (for [index (iterator.range 0 (string-length expected))]
    (test.assert-true
      (=
        (byte_buf.ref (& response.bytes) index)
        (byte_buf.bytes-ref (byte_buf.str-as-bytes (& expected)) index))
      "body byte")))

(define (completed
  [step : collect.HttpCollectStep]
  [status : i64]
  [expected : String]
  [capacity : i64]
  [trailer? : bool]) : exchange.HttpExchangeDisposition
  (match step
    [(HttpCollectComplete response disposition)
      (check-response (& response) status expected)
      (test.assert-i64-eq
        (byte_buf.capacity (& response.bytes))
        capacity
        "backing capacity")
      (test.assert-i64-eq
        (http.headers-len (& response.completion.trailers))
        (if trailer?
          1
          0)
        "trailer count")
      (when
        trailer?
        (let
          [field (http.headers-ref (& response.completion.trailers) 0)]
          [expected-trailer : String "verified"]
          (test.assert-true
            (http.bytes-eq-ascii-case
              (http.header-value-bytes (& field.value))
              (byte_buf.str-as-bytes (& expected-trailer)))
            "preserved trailer value")
          (test.assert-true
            (match field.sensitivity
              [(HttpHeaderSensitive) true]
              [_ false])
            "preserved trailer policy")))
      disposition]
    [(HttpCollectPending _ state)
      (collect.collect-abandon state)
      (io.panic "expected completion, got pending")]
    [(HttpCollectFailed _) (io.panic "expected completion, got failure")]))

(define (reusable [disposition : exchange.HttpExchangeDisposition]) : exchange.HttpExchangeConnection
  (match disposition
    [(HttpExchangeReusable connection)
      (test.assert-i64-eq closes 0 "reusable is open")
      connection]
    [(HttpExchangeClosed) (io.panic "expected reusable connection")]))

(define (closed [disposition : exchange.HttpExchangeDisposition]) : unit
  (match disposition
    [(HttpExchangeClosed) (test.assert-i64-eq closes 1 "closed disposition")]
    [(HttpExchangeReusable connection)
      (exchange.exchange-close connection)
      (io.panic "expected closed connection")]))

(define (fixed-head) : String
  "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n")

(define (empty-head) : String
  "HTTP/1.1 204 No Content\r\n\r\n")

(define (eof-head) : String
  "HTTP/1.1 200 OK\r\n\r\n")

(define (chunk-head) : String
  "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: x-check\r\n\r\n")

(define (chunk-tail) : String
  "3\r\nabc\r\n0\r\nx-check: verified\r\n\r\n")

(define (start-next [disposition : exchange.HttpExchangeDisposition]) : exchange.HttpExchangePending
  (set! fixture-head (empty-head))
  (set! fixture-body "")
  (set! fixture-at 0)
  (set! fixture-terminal-at 0)
  (start (reusable disposition)))

(define (binary-body) : String
  (byte_buf.to-string
    (byte_buf.set!
      (byte_buf.set! (byte_buf.from-string "abc") 1 (cast 0 : u8))
      2
      (cast 255 : u8))))

(define (fixed-and-empty) : unit
  (for [cap (iterator.range 3 6)]
    (script (fixed-head) (binary-body) 1)
    (exchange.exchange-close
      (reusable
        (completed (drive (collect-plain cap)) 200 (binary-body) 3 false))))
  (script (fixed-head) "abc" 4096)
  (let
    [error : collect.HttpCollectError (failed (collect-plain 2) 0)]
    (test.assert-i64-eq reads 1 "oversize refused before body read")
    (test.assert-i64-eq
      error.counts.response-body-consumed
      0
      "preflight wire count")
    (test.assert-true
      (match error.cause
        [(HttpCollectDeclaredSize declared cap) (and (= declared 3) (= cap 2))]
        [_ false])
      "typed preflight refusal"))
  (script
    "HTTP/1.1 200 OK\r\nContent-Length: 9223372036854775807\r\n\r\n"
    ""
    4096)
  (failed (collect-plain 0) 0)
  (test.assert-i64-eq reads 1 "large declaration refused before body read")
  (script "HTTP/1.1 304 Not Modified\r\nContent-Length: 42\r\n\r\n" "" 4096)
  (exchange.exchange-close
    (reusable (completed (drive (collect-plain 0)) 304 "" 0 false)))
  (script (fixed-head) "abc" 4096)
  (exchange.exchange-close
    (reusable
      (completed
        (drive
          (start-collect
            (start-next (completed (drive (collect-plain 3)) 200 "abc" 3 false))
            (limit 0)))
        204
        ""
        0
        false)))
  (test.assert-i64-eq writes 2 "same transport accepted a second request")
  (test.assert-i64-eq closes 1 "reused transport closed once"))

(define (reject-partially-streamed-response) : unit
  (script (fixed-head) "abc" 4096)
  (let
    [output : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 1))]
    (match (exchange.exchange-body-step
      (await-response (start (open-fixture (body.HttpBodyPlainTransport))))
      (exchange.HttpExchangeContinue)
      (byte_buf.as-mut-bytes (&mut output)))
      [(HttpExchangeBodyData count response)
        (let
          [head : (& response http.HttpResponseHead)
            (exchange.exchange-response-head (& response))]
          (test.assert-i64-eq
            head.status.code
            200
            "checked head after streaming"))
        (let
          [error : collect.HttpCollectError
            (failed (collect.collect-start response (limit 3)) 0)]
          (test.assert-i64-eq count 1 "streamed bytes")
          (test.assert-i64-eq
            error.counts.response-body-consumed
            1
            "retained wire count")
          (test.assert-i64-eq
            reads
            2
            "already-read refusal performs no extra I/O")
          (test.assert-true
            (match error.cause
              [(HttpCollectAlreadyRead decoded) (= decoded 1)]
              [_ false])
            "already-read refusal"))]
      [_ (io.panic "expected initial body data")])))

(define (assert-overflow [step : collect.HttpCollectStep] [cap : i64]) : unit
  (test.assert-true
    (match (failed (drive step) cap).cause
      [(HttpCollectCapExceeded) true]
      [_ false])
    "typed payload overflow"))

(define (unknown-length) : unit
  (for [fragment (iterator.range 1 (+ (string-length (chunk-tail)) 1))]
    (script (chunk-head) (chunk-tail) fragment)
    (exchange.exchange-close
      (reusable (completed (drive (collect-plain 3)) 200 "abc" 3 true)))
    (script (chunk-head) (chunk-tail) fragment)
    (assert-overflow (collect-plain 2) 2))
  (script (chunk-head) "0\r\n\r\n" 1)
  (exchange.exchange-close
    (reusable (completed (drive (collect-plain 0)) 200 "" 0 false)))
  (script (chunk-head) "1\r\na\r\n0\r\n\r\n" 4096)
  (assert-overflow (collect-plain 0) 0)
  (script (chunk-head) "40000000\r\nx" 4096)
  (assert-overflow (collect-plain 0) 0)
  (test.assert-i64-eq
    reads
    2
    "large chunk is refused on its first payload byte")
  (script (eof-head) "" 1)
  (closed (completed (drive (collect-plain 0)) 200 "" 0 false))
  (script (eof-head) "abc" 1)
  (closed (completed (drive (collect-plain 3)) 200 "abc" 3 false))
  (script (eof-head) "abcd" 4096)
  (assert-overflow (collect-plain 3) 3)
  (script (eof-head) "abc" 4096)
  (set! fixture-terminal (body.HttpBodyTlsCloseNotify))
  (closed
    (completed
      (drive
        (start-collect
          (start (open-fixture (body.HttpBodyTlsTransport)))
          (limit 3)))
      200
      "abc"
      3
      false))
  (script (eof-head) "abc" 4096)
  (set! fixture-terminal (body.HttpBodyTlsIncompleteClose))
  (failed
    (drive
      (start-collect
        (start (open-fixture (body.HttpBodyTlsTransport)))
        (limit 3)))
    3)
  unit)

(define (interrupt-at
  [step : collect.HttpCollectStep]
  [boundary : i64]
  [control : exchange.HttpExchangeControl]) : collect.HttpCollectStep
  (match step
    [(HttpCollectPending _ state)
      (if (= fixture-at (+ (string-length fixture-head) boundary))
        (collect.collect-step state control)
        (interrupt-at
          (collect.collect-step state (exchange.HttpExchangeContinue))
          boundary
          control))]
    [(HttpCollectComplete _ disposition)
      (exchange.exchange-drop-disposition disposition)
      (io.panic "completed before interruption")]
    [(HttpCollectFailed _) (io.panic "failed before interruption")]))

(define (payload-at [boundary : i64]) : i64
  (math.i64-min (math.i64-max (- boundary 3) 0) 3))

(define (interruption-and-errors) : unit
  (for [boundary (iterator.range 0 (string-length (chunk-tail)))]
    (script (chunk-head) (chunk-tail) 1)
    (let
      [error : collect.HttpCollectError
        (failed
          (interrupt-at
            (collect-plain 3)
            boundary
            (exchange.HttpExchangeCancel))
          (payload-at boundary))]
      (test.assert-i64-eq
        error.counts.response-body-consumed
        boundary
        "cancellation offset")
      (test.assert-true
        (match error.cause
          [(HttpCollectInterrupted (HttpBodyCancelled)) true]
          [_ false])
        "typed cancellation"))
    (script (chunk-head) (chunk-tail) 1)
    (set! fixture-terminal-at boundary)
    (set! fixture-terminal (body.HttpBodyIoFailure))
    (let
      [error : collect.HttpCollectError
        (failed (drive (collect-plain 3)) (payload-at boundary))]
      (test.assert-i64-eq
        error.counts.response-body-consumed
        boundary
        "failed transport offset")
      (test.assert-true
        (match error.cause
          [(HttpCollectExchangeFailure (HttpExchangeBodyError detail))
            (match detail.kind
              [(HttpBodyIncomplete (HttpBodyIoFailure)) true]
              [_ false])]
          [_ false])
        "typed I/O failure")))
  (script (fixed-head) "abc" 1)
  (test.assert-true
    (match (failed
      (interrupt-at (collect-plain 3) 3 (exchange.HttpExchangeTimeout))
      3).cause
      [(HttpCollectInterrupted (HttpBodyTimeout)) true]
      [_ false])
    "timeout after decoder completes")
  (script (empty-head) "" 1)
  (failed (interrupt-at (collect-plain 0) 0 (exchange.HttpExchangeCancel)) 0)
  (script (fixed-head) "ab" 1)
  (failed (drive (collect-plain 3)) 2)
  (script (chunk-head) "1\r\na?\n" 1)
  (failed (drive (collect-plain 1)) 1)
  (script (fixed-head) "abcd" 4096)
  (test.assert-true
    (match (failed (drive (collect-plain 3)) 3).cause
      [(HttpCollectExchangeFailure (HttpExchangeUnexpectedSuffix _)) true]
      [_ false])
    "buffered suffix poisons")
  (script (fixed-head) "abc" 4096)
  (set! fixture-block-at 0)
  (match (collect-plain 3)
    [(HttpCollectPending _ state)
      (match (collect.collect-step state (exchange.HttpExchangeContinue))
        [(HttpCollectPending (HttpExchangeReadable) waiting)
          (collect.collect-drop-step
            (collect.collect-step waiting (exchange.HttpExchangeCancel)))
          (test.assert-i64-eq closes 1 "blocked cancellation closes")]
        [_ (io.panic "expected readable interest")])]
    [_ (io.panic "expected active collector")])
  (script (fixed-head) "abc" 4096)
  (collect.collect-drop-step (collect-plain 3))
  (test.assert-i64-eq closes 1 "dropping pending closes"))

(define (large-body) : unit
  (script (eof-head) "" 16384)
  (set! fixture-generated 1073741824)
  (set! fixture-terminal-at fixture-generated)
  (assert-overflow (collect-plain 1024) 1024)
  (test.assert-i64-eq reads 2 "no reads after cap breach")
  (test.assert-i64-eq
    (- fixture-at (string-length fixture-head))
    16384
    "fixed receive allocation"))

(define (main) : i64
  ;; A separate process can measure the large-body case in isolation.
  (when (> (io.arg-count) 1) (large-body) (return 42))
  (test.assert-true
    (match (collect.collect-limit -1)
      [(HttpCollectInvalidLimit cap) (= cap -1)]
      [_ false])
    "negative cap")
  (test.assert-true
    (match (collect.collect-limit 9223372036854775807)
      [(HttpCollectInvalidLimit cap) (= cap 9223372036854775807)]
      [_ false])
    "impossible cap")
  (test.assert-true
    (match (collect.collect-limit (+ (collect.max-collect-bytes) 1))
      [(HttpCollectInvalidLimit _) true]
      [_ false])
    "portable ceiling")
  (fixed-and-empty)
  (reject-partially-streamed-response)
  (unknown-length)
  (interruption-and-errors)
  (large-body)
  42)