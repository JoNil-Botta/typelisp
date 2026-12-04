(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)
(import stdlib.test)

(define script-wire : (Array u8 256)
  (make-array u8 256))
(define script-wire-length : i64
  0)
(define script-read-at : i64
  0)
(define script-split : i64
  0)
(define script-read-limit : i64
  256)
(define script-max-offer : i64
  65536)
(define script-write-limit : i64
  256)
(define script-read-calls : i64
  0)
(define script-write-calls : i64
  0)
(define script-close-calls : i64
  0)
(define script-capture : (Array u8 256)
  (make-array u8 256))
(define script-read-after-bytes : i64
  0)
(define script-final-after-bytes : i64
  0)
(define script-final-blocks : i64
  0)
(define script-written : i64
  0)
(define script-exchange-write-at : i64
  0)
(define script-read-event-at : i64
  0)
(define script-write-event-at : i64
  0)
(define script-read-event : exchange.HttpExchangeIo
  (exchange.HttpExchangeWouldBlock))
(define script-write-event : exchange.HttpExchangeIo
  (exchange.HttpExchangeWouldBlock))
(define script-terminal : body.HttpBodyTerminalSignal
  (body.HttpBodyOrderlyEof))

(define (reset-script [wire : String] [split : i64]) : unit
  (let
    [input : (& wire bytes) (byte_buf.str-as-bytes (& wire))]
    (set! script-wire-length (byte_buf.bytes-length input))
    (for [index (iterator.range 0 script-wire-length)]
      (set! (array-ref script-wire index) (byte_buf.bytes-ref input index))))
  (set! script-read-at 0)
  (set! script-split split)
  (set! script-read-limit 256)
  (set! script-write-limit 256)
  (set! script-max-offer 65536)
  (set! script-read-calls 0)
  (set! script-write-calls 0)
  (set! script-close-calls 0)
  (set! script-written 0)
  (set! script-read-after-bytes 0)
  (set! script-final-after-bytes 0)
  (set! script-final-blocks 0)
  (set! script-exchange-write-at 0)
  (set! script-read-event-at 0)
  (set! script-write-event-at 0)
  (set! script-read-event (exchange.HttpExchangeWouldBlock))
  (set! script-write-event (exchange.HttpExchangeWouldBlock))
  (set! script-terminal (body.HttpBodyOrderlyEof)))

(define (lesser [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

(define (script-read [context : i64] [output : (&mut bytes)]) : exchange.HttpExchangeIo
  (test.assert-i64-eq context 17 "read context")
  (test.assert-true
    (and
      (> (byte_buf.bytes-mut-length output) 0)
      (<= (byte_buf.bytes-mut-length output) script-max-offer))
    "bounded read offer")
  (test.assert-i64-eq script-close-calls 0 "read after close")
  (set! script-read-calls (+ script-read-calls 1))
  (when (= script-read-calls script-read-event-at) (return script-read-event))
  (when
    (<
      script-written
      (if (< script-read-at script-split)
        script-read-after-bytes
        script-final-after-bytes))
    (return (exchange.HttpExchangeWouldBlock)))
  (when
    (and (>= script-read-at script-split) (> script-final-blocks 0))
    (set! script-final-blocks (- script-final-blocks 1))
    (return (exchange.HttpExchangeWouldBlock)))
  (let
    [end : i64
      (if (< script-read-at script-split)
        script-split
        script-wire-length)]
    [count : i64
      (lesser
        (- end script-read-at)
        (lesser script-read-limit (byte_buf.bytes-mut-length output)))]
    (when (= count 0) (return (exchange.HttpExchangeTerminal script-terminal)))
    (for [index (iterator.range 0 count)]
      (byte_buf.bytes-set!
        output
        index
        (array-ref script-wire (+ script-read-at index))))
    (set! script-read-at (+ script-read-at count))
    (exchange.HttpExchangeProgress count)))

(define (script-write [context : i64] [input : (& bytes)]) : exchange.HttpExchangeIo
  (test.assert-i64-eq context 17 "write context")
  (test.assert-true
    (and
      (> (byte_buf.bytes-length input) 0)
      (<= (byte_buf.bytes-length input) script-max-offer))
    "bounded write offer")
  (test.assert-i64-eq script-close-calls 0 "write after close")
  (set! script-write-calls (+ script-write-calls 1))
  (when
    (= script-write-calls script-write-event-at)
    (return script-write-event))
  (let
    [count : i64 (lesser script-write-limit (byte_buf.bytes-length input))]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref script-capture (+ script-written index))
        (byte_buf.bytes-ref input index)))
    (set! script-written (+ script-written count))
    (exchange.HttpExchangeProgress count)))

(define (script-close [context : i64]) : unit
  (test.assert-i64-eq context 17 "close context")
  (set! script-close-calls (+ script-close-calls 1))
  (test.assert-i64-eq script-close-calls 1 "close twice"))

(define (script-adapter [transport : body.HttpBodyTransport]) : exchange.HttpExchangeAdapter
  (exchange.exchange-adapter 17 script-read script-write script-close transport))

(define (open-script [transport : body.HttpBodyTransport]) : exchange.HttpExchangeConnection
  (exchange.exchange-open (script-adapter transport)))

(define (bytes-equal? [actual : (& bytes)] [expected : (& bytes)]) : bool
  (let
    [len : i64 (byte_buf.bytes-length actual)]
    (when (!= len (byte_buf.bytes-length expected)) (return false))
    (for [index (iterator.range 0 len)]
      (when
        (!=
          (byte_buf.bytes-ref actual index)
          (byte_buf.bytes-ref expected index))
        (return false)))
    true))

(define (assert-bytes [actual : (& bytes)] [expected : String]) : unit
  (test.assert-true
    (bytes-equal? actual (byte_buf.str-as-bytes (& expected)))
    "byte contents"))

(define (assert-request [expected : String]) : unit
  (let
    [wire : (& expected bytes) (byte_buf.str-as-bytes (& expected))]
    [length : i64 (byte_buf.bytes-length wire)]
    (test.assert-i64-eq script-written length "request length")
    (for [index (iterator.range 0 length)]
      (test.assert-true
        (= (array-ref script-capture index) (byte_buf.bytes-ref wire index))
        "serialized request"))))

(define (header [name : String] [value : String]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderValue (byte_buf.from-string value))
    (http.HttpHeaderPublic)))

(define (request-headers) : http.HttpHeaders
  (http.headers-append (http.headers-empty) (header "Host" "example.test")))

(define (trailer-policy) : policy.HttpTrailerPolicy
  (match (policy.trailer-policy-add
    (policy.trailer-policy-empty)
    (http.HttpHeaderName (byte_buf.from-string "x-check"))
    (http.HttpHeaderSensitive)
    (policy.HttpTrailerAtMostOnce))
    [(HttpTrailerPolicyAddOk rules)
      (match (policy.trailer-policy-add
        rules
        (http.HttpHeaderName (byte_buf.from-string "x-count"))
        (http.HttpHeaderPublic)
        (policy.HttpTrailerAtMostOnce))
        [(HttpTrailerPolicyAddOk result) result]
        [_ (io.panic "second trailer policy setup")])]
    [_ (io.panic "trailer policy setup")]))

(define (start
  [conn : exchange.HttpExchangeConnection]
  [method : String]
  [headers : http.HttpHeaders]
  [limits : exchange.HttpExchangeLimits]) : exchange.HttpExchangeStart
  (set! script-exchange-write-at script-written)
  (exchange.exchange-start
    conn
    (http.HttpMethod (byte_buf.from-string method))
    (http.HttpRequestTarget (byte_buf.from-string "/"))
    headers
    limits
    (trailer-policy)))

(define (started [result : exchange.HttpExchangeStart]) : exchange.HttpExchangePending
  (match result
    [(HttpExchangeStarted pending) pending]
    [(HttpExchangeRejected _ conn)
      (exchange.exchange-close conn)
      (io.panic "unexpected request rejection")]))

(define (advance-head
  [pending : exchange.HttpExchangePending]
  [info-count : i64]) : exchange.HttpExchangeBody
  (match (exchange.exchange-head-step pending (exchange.HttpExchangeContinue))
    [(HttpExchangeHeadPending _ next) (advance-head next info-count)]
    [(HttpExchangeInformational interim next)
      (test.assert-i64-eq
        interim.status.code
        (if (= info-count 2)
          103
          100)
        "informational order")
      (advance-head next (- info-count 1))]
    [(HttpExchangeResponse stream)
      (test.assert-i64-eq info-count 0 "informational count")
      stream]
    [(HttpExchangeHeadFailed _) (io.panic "unexpected response head failure")]))

(defstruct Finished
  (:cleanup drop-finished)
  (completion body.HttpBodyCompletion)
  (counts exchange.HttpExchangeCounts)
  (disposition exchange.HttpExchangeDisposition (:owned)))

(define (drain-with-upload
  [stream : exchange.HttpExchangeBody]
  [expected : (& expected bytes)]
  [offset : i64]
  [output-bytes : i64]
  [complete-control : exchange.HttpExchangeControl]
  [request-body-wire : i64]) : Finished
  (let
    [output : byte_buf.ByteBuf
      (byte_buf.from-array (__tl_make-array u8 output-bytes))]
    (match (exchange.exchange-body-step
      stream
      (if (= offset (byte_buf.bytes-length expected))
        complete-control
        (exchange.HttpExchangeContinue))
      (byte_buf.as-mut-bytes (&mut output)))
      [(HttpExchangeBodyPending _ next)
        (drain-with-upload
          next
          expected
          offset
          output-bytes
          complete-control
          request-body-wire)]
      [(HttpExchangeBodyData count next)
        (test.assert-true
          (and (> count 0) (<= count output-bytes))
          "bounded body data")
        (test.assert-true
          (bytes-equal?
            (byte_buf.bytes-slice-view (byte_buf.as-bytes (& output)) 0 count)
            (byte_buf.bytes-slice-view expected offset count))
          "body contents")
        (drain-with-upload
          next
          expected
          (+ offset count)
          output-bytes
          complete-control
          request-body-wire)]
      [(HttpExchangeBodyComplete _ completion counts disposition)
        (test.assert-i64-eq
          offset
          (byte_buf.bytes-length expected)
          "complete delivery")
        (test.assert-i64-eq completion.decoded offset "decoded evidence")
        (test.assert-i64-eq
          completion.wire-consumed
          counts.response-body-consumed
          "wire evidence")
        (test.assert-i64-eq
          counts.request-head-accepted
          (- script-written (+ script-exchange-write-at request-body-wire))
          "write evidence")
        (test.assert-i64-eq
          counts.request-body-accepted
          request-body-wire
          "upload wire progress")
        (Finished completion counts disposition)]
      [(HttpExchangeBodyFailed _) (io.panic "unexpected body failure")])))

(define (drain
  [stream : exchange.HttpExchangeBody]
  [expected : (& expected bytes)]
  [offset : i64]
  [output-bytes : i64]
  [complete-control : exchange.HttpExchangeControl]) : Finished
  (drain-with-upload stream expected offset output-bytes complete-control 0))

(define (assert-complete
  [finished : Finished]
  [head-bytes : i64]
  [wire-bytes : i64]
  [trailers : bool]
  [closed : bool]) : unit
  (test.assert-i64-eq
    finished.counts.response-head-consumed
    head-bytes
    "head consumption")
  (test.assert-i64-eq
    finished.counts.response-body-consumed
    wire-bytes
    "body consumption")
  (test.assert-i64-eq
    (http.headers-len (& finished.completion.trailers))
    (if trailers
      1
      0)
    "trailer count")
  (when
    trailers
    (let
      [field : (& finished http.HttpHeaderField)
        (http.headers-ref (& finished.completion.trailers) 0)]
      (assert-bytes (http.header-value-bytes (& field.value)) "verified")
      (test.assert-true
        (match (http.header-field-sensitivity field)
          [(HttpHeaderSensitive) true]
          [_ false])
        "trailer policy sensitivity")))
  (match finished.disposition
    [(HttpExchangeClosed)
      (test.assert-true closed "unexpected close")
      (test.assert-i64-eq script-close-calls 1 "closed disposition")]
    [(HttpExchangeReusable connection)
      (test.assert-true (not closed) "unexpected reuse")
      (test.assert-i64-eq script-close-calls 0 "reusable open")
      (exchange.exchange-close connection)]))

(define (check-layout
  [wire : String]
  [split : i64]
  [single-byte : bool]
  [expected : String]
  [info-count : i64]
  [head-bytes : i64]
  [trailer? : bool]) : unit
  (let
    [wire-bytes : i64 (string-length wire)]
    (reset-script wire split)
    (set! script-read-event-at 1)
    (set! script-write-event-at 2)
    (set!
      script-write-limit
      (if single-byte
        1
        7))
    (when single-byte (set! script-read-limit 1))
    (assert-complete
      (drain
        (final-body
          (advance-head
            (started
              (start
                (open-script (body.HttpBodyPlainTransport))
                "GET"
                (request-headers)
                (exchange.default-exchange-limits)))
            info-count)
          200)
        (byte_buf.str-as-bytes (& expected))
        0
        2
        (exchange.HttpExchangeContinue))
      head-bytes
      (- wire-bytes head-bytes)
      trailer?
      false)
    (assert-request "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")))

(define (layout-fixtures) : unit
  (let
    [fixed-head : String "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n"]
    [chunk-heads : String
      "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: x-check\r\n\r\n"]
    [fixed-head-bytes : i64 (string-length fixed-head)]
    [chunk-head-bytes : i64 (string-length chunk-heads)]
    [fixed-length : i64 (+ fixed-head-bytes 5)]
    [chunk-length : i64
      (+
        chunk-head-bytes
        (string-length
          "2;a=1\r\nhe\r\n3\r\nllo\r\n0\r\nx-check: verified\r\n\r\n"))]
    (for [split (iterator.range 0 fixed-length)]
      (check-layout
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"
        split
        false
        "hello"
        0
        fixed-head-bytes
        false))
    (for [split (iterator.range 0 chunk-length)]
      (check-layout
        "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: x-check\r\n\r\n2;a=1\r\nhe\r\n3\r\nllo\r\n0\r\nx-check: verified\r\n\r\n"
        split
        false
        "hello"
        2
        chunk-head-bytes
        true))
    (check-layout
      "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"
      0
      true
      "hello"
      0
      fixed-head-bytes
      false)))

(define (default-start [method : String] [transport : body.HttpBodyTransport]) : exchange.HttpExchangePending
  (started
    (start
      (open-script transport)
      method
      (request-headers)
      (exchange.default-exchange-limits))))

(define (final-body [stream : exchange.HttpExchangeBody] [status : i64]) : exchange.HttpExchangeBody
  (let
    [head : (& stream http.HttpResponseHead)
      (exchange.exchange-response-head (& stream))]
    (test.assert-i64-eq head.status.code status "response status"))
  stream)

(define (finish-success
  [pending : exchange.HttpExchangePending]
  [status : i64]
  [expected : String]
  [control : exchange.HttpExchangeControl]) : Finished
  (drain
    (final-body (advance-head pending 0) status)
    (byte_buf.str-as-bytes (& expected))
    0
    2
    control))

(define (reuse [finished : Finished]) : exchange.HttpExchangeConnection
  (match finished.disposition
    [(HttpExchangeReusable connection) connection]
    [(HttpExchangeClosed) (io.panic "wanted a reusable connection")]))

(define (completion-fixtures) : unit
  (reset-script "HTTP/1.1 200 OK\r\nContent-Length: 42\r\n\r\n" 0)
  (let
    [length : i64 script-wire-length]
    (assert-complete
      (finish-success
        (default-start "HEAD" (body.HttpBodyPlainTransport))
        200
        ""
        (exchange.HttpExchangeContinue))
      length
      0
      false
      false))
  (reset-script "HTTP/1.1 304 Not Modified\r\nContent-Length: 42\r\n\r\n" 0)
  (assert-complete
    (finish-success
      (default-start "GET" (body.HttpBodyPlainTransport))
      304
      ""
      (exchange.HttpExchangeContinue))
    script-wire-length
    0
    false
    false)
  (reset-script
    "HTTP/1.1 204 No Content\r\nConnection: other\r\nConnection: more, ClOsE\r\n\r\n"
    0)
  (assert-complete
    (finish-success
      (default-start "GET" (body.HttpBodyPlainTransport))
      204
      ""
      (exchange.HttpExchangeContinue))
    script-wire-length
    0
    false
    true)
  (reset-script "HTTP/1.1 204 No Content\r\n\r\n" 0)
  (assert-complete
    (finish-success
      (started
        (start
          (open-script (body.HttpBodyPlainTransport))
          "GET"
          (http.headers-append (request-headers) (header "Connection" "close"))
          (exchange.default-exchange-limits)))
      204
      ""
      (exchange.HttpExchangeContinue))
    script-wire-length
    0
    false
    true)
  (reset-script "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello" 0)
  (assert-complete
    (finish-success
      (default-start "GET" (body.HttpBodyPlainTransport))
      200
      "hello"
      (exchange.HttpExchangeCancel))
    (- script-wire-length 5)
    5
    false
    true)
  (test.assert-i64-eq script-read-calls 1 "complete body never polls for EOF")
  (reset-script "HTTP/1.1 200 OK\r\n\r\nhello" 0)
  (assert-complete
    (finish-success
      (default-start "GET" (body.HttpBodyPlainTransport))
      200
      "hello"
      (exchange.HttpExchangeContinue))
    (- script-wire-length 5)
    5
    false
    true)
  (test.assert-i64-eq script-read-calls 2 "close-delimited body reads EOF")
  (reset-script "HTTP/1.1 200 OK\r\n\r\nhello" 0)
  (set! script-terminal (body.HttpBodyTlsCloseNotify))
  (assert-complete
    (finish-success
      (default-start "GET" (body.HttpBodyTlsTransport))
      200
      "hello"
      (exchange.HttpExchangeContinue))
    (- script-wire-length 5)
    5
    false
    true))

(define (reuse-fixture) : unit
  (let
    [first : String "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi"]
    [boundary : i64 (string-length first)]
    ;; The first read ends exactly at the first response boundary.
    (reset-script
      "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhiHTTP/1.1 204 No Content\r\n\r\n"
      boundary)
    (assert-complete
      (finish-success
        (started
          (start
            (reuse
              (finish-success
                (default-start "GET" (body.HttpBodyPlainTransport))
                200
                "hi"
                (exchange.HttpExchangeContinue)))
            "GET"
            (request-headers)
            (exchange.default-exchange-limits)))
        204
        ""
        (exchange.HttpExchangeContinue))
      (- script-wire-length boundary)
      0
      false
      false)
    (test.assert-i64-eq script-read-calls 2 "two response reads")
    (assert-request
      "GET / HTTP/1.1\r\nHost: example.test\r\n\r\nGET / HTTP/1.1\r\nHost: example.test\r\n\r\n")))

(define (head-failure
  [pending : exchange.HttpExchangePending]
  [control : exchange.HttpExchangeControl]) : exchange.HttpExchangeError
  (match (exchange.exchange-head-step pending control)
    [(HttpExchangeHeadPending _ next) (head-failure next control)]
    [(HttpExchangeInformational _ next) (head-failure next control)]
    [(HttpExchangeHeadFailed error)
      (test.assert-i64-eq script-close-calls 1 "head failure closes")
      error]
    [(HttpExchangeResponse stream)
      (exchange.exchange-abandon-body stream)
      (io.panic "unexpected response")]))

(define (body-failure
  [stream : exchange.HttpExchangeBody]
  [control : exchange.HttpExchangeControl]) : exchange.HttpExchangeError
  (let
    [output : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 2))]
    (match (exchange.exchange-body-step
      stream
      control
      (byte_buf.as-mut-bytes (&mut output)))
      [(HttpExchangeBodyPending _ next) (body-failure next control)]
      [(HttpExchangeBodyData _ next) (body-failure next control)]
      [(HttpExchangeBodyFailed error)
        (test.assert-i64-eq script-close-calls 1 "body failure closes")
        error]
      [(HttpExchangeBodyComplete _ _ _ disposition)
        (exchange.exchange-drop-disposition disposition)
        (io.panic "unexpected completion")])))

(define (suffix-failure
  [wire : String]
  [method : String]
  [status : i64]
  [wire-body : i64]) : unit
  (reset-script wire 0)
  (let
    [error : exchange.HttpExchangeError
      (body-failure
        (final-body
          (advance-head (default-start method (body.HttpBodyPlainTransport)) 0)
          status)
        (exchange.HttpExchangeContinue))]
    (test.assert-true
      (match error.phase
        [(HttpExchangeResponseBody) true]
        [_ false])
      "suffix phase")
    (test.assert-i64-eq
      error.counts.response-body-consumed
      wire-body
      "suffix excluded from consumption")
    (test.assert-i64-eq
      script-read-calls
      1
      "suffix retained from the same read")
    (match error.cause
      [(HttpExchangeUnexpectedSuffix suffix)
        (assert-bytes (exchange.exchange-suffix (& suffix)) "NEXT")]
      [_ (io.panic "missing exact suffix")])))

(define (failures-fixtures) : unit
  (suffix-failure
    "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabcNEXT"
    "GET"
    200
    3)
  (suffix-failure
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\n\r\nNEXT"
    "GET"
    200
    11)
  (suffix-failure
    "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nNEXT"
    "HEAD"
    200
    0)
  (suffix-failure "HTTP/1.1 204 No Content\r\n\r\nNEXT" "GET" 204 0)
  ;; Lowercase head is an ordinary extension method.
  (reset-script "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na" 0)
  (assert-complete
    (finish-success
      (default-start "head" (body.HttpBodyPlainTransport))
      200
      "a"
      (exchange.HttpExchangeContinue))
    (- script-wire-length 1)
    1
    false
    false)
  (reset-script "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhi" 0)
  (let
    [error : exchange.HttpExchangeError
      (body-failure
        (final-body
          (advance-head (default-start "GET" (body.HttpBodyPlainTransport)) 0)
          200)
        (exchange.HttpExchangeContinue))]
    (test.assert-i64-eq
      error.counts.response-body-consumed
      2
      "partial body evidence")
    (test.assert-true
      (match error.cause
        [(HttpExchangeBodyError detail)
          (match detail.kind
            [(HttpBodyIncomplete (HttpBodyOrderlyEof)) true]
            [_ false])]
        [_ false])
      "premature fixed EOF"))
  (reset-script "HTTP/1.1 200 OK\r\n\r\nx" 0)
  (set! script-terminal (body.HttpBodyTlsIncompleteClose))
  (let
    [error : exchange.HttpExchangeError
      (body-failure
        (final-body
          (advance-head (default-start "GET" (body.HttpBodyTlsTransport)) 0)
          200)
        (exchange.HttpExchangeContinue))]
    (test.assert-true
      (match error.cause
        [(HttpExchangeBodyError detail)
          (match detail.kind
            [(HttpBodyIncomplete (HttpBodyTlsIncompleteClose)) true]
            [_ false])]
        [_ false])
      "TLS truncation"))
  (reset-script "HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n" 0)
  (let
    [error : exchange.HttpExchangeError
      (head-failure
        (default-start "GET" (body.HttpBodyPlainTransport))
        (exchange.HttpExchangeContinue))]
    (test.assert-true
      (match error.cause
        [(HttpExchangeHeadError detail)
          (match detail.kind
            [(HttpInvalidVersion) true]
            [_ false])]
        [_ false])
      "HTTP/1.0 conservatively rejected"))
  (reset-script "HTTP/1.1 101 Switching Protocols\r\n\r\n" 0)
  (let
    [error : exchange.HttpExchangeError
      (head-failure
        (default-start "GET" (body.HttpBodyPlainTransport))
        (exchange.HttpExchangeContinue))]
    (test.assert-true
      (match error.cause
        [(HttpExchangeSwitchingProtocols) true]
        [_ false])
      "101 rejected"))
  (reset-script "HTTP/1.1 103 Early Hints\r\n\r\n" 0)
  (let
    [limits : exchange.HttpExchangeLimits (exchange.default-exchange-limits)]
    (set! limits.max-informational 0)
    (let
      [error : exchange.HttpExchangeError
        (head-failure
          (started
            (start
              (open-script (body.HttpBodyPlainTransport))
              "GET"
              (request-headers)
              limits))
          (exchange.HttpExchangeContinue))]
      (test.assert-i64-eq
        error.counts.response-head-consumed
        script-wire-length
        "bounded informational consumption")
      (test.assert-true
        (match error.cause
          [(HttpExchangeTooManyInformational) true]
          [_ false])
        "informational limit"))))

(define (bad-io-fixture [count : i64] [write? : bool]) : unit
  (reset-script "" 0)
  (if write?
    (begin
      (set! script-write-event-at 2)
      (set! script-write-limit 1)
      (set! script-write-event (exchange.HttpExchangeProgress count)))
    (begin
      (set! script-read-event-at 1)
      (set! script-read-event (exchange.HttpExchangeProgress count))))
  (let
    [error : exchange.HttpExchangeError
      (head-failure
        (default-start "GET" (body.HttpBodyPlainTransport))
        (exchange.HttpExchangeContinue))]
    (test.assert-true
      (match error.phase
        [(HttpExchangeRequestHead) write?]
        [(HttpExchangeResponseHead) (not write?)]
        [_ false])
      "invalid I/O phase")
    (test.assert-i64-eq
      error.counts.request-head-accepted
      script-written
      "exact accepted bytes")
    (test.assert-i64-eq
      error.counts.response-head-consumed
      0
      "invalid read never advances")
    (test.assert-true
      (match error.cause
        [(HttpExchangeInvalidIoCount reported offered)
          (and (= reported count) (> offered 0))]
        [_ false])
      "invalid I/O count")
    (test.assert-true
      (match error.retry-evidence
        [(HttpExchangeBytesMayBeObserved) true]
        [_ false])
      "request progress evidence")))

(define (assert-preflight-rejection
  [headers : http.HttpHeaders]
  [method : String]
  [expected : i64]) : unit
  (reset-script "" 0)
  (match (start
    (open-script (body.HttpBodyPlainTransport))
    method
    headers
    (exchange.default-exchange-limits))
    [(HttpExchangeRejected reason connection)
      (test.assert-i64-eq
        (match reason
          [(HttpExchangeUnsupportedExpect) 1]
          [(HttpExchangeUnsupportedConnect) 2]
          [(HttpExchangeUnsupportedUpgrade) 3]
          [(HttpExchangeInvalidRequest detail)
            (match detail.kind
              [(HttpRequestBodyPlanMismatch) 4]
              [_ 0])]
          [_ 0])
        expected
        "local request rejection")
      (test.assert-i64-eq script-close-calls 0 "rejection retains connection")
      (test.assert-i64-eq
        (+ script-read-calls script-write-calls)
        0
        "invalid request performs no I/O")
      (exchange.exchange-close connection)
      (test.assert-i64-eq
        script-close-calls
        1
        "returned connection closes once")]
    [(HttpExchangeStarted pending)
      (exchange.exchange-abandon-head pending)
      (io.panic "unsupported request started")]))

(define (interruption-fixtures) : unit
  (reset-script "" 0)
  (let
    [error : exchange.HttpExchangeError
      (head-failure
        (default-start "GET" (body.HttpBodyPlainTransport))
        (exchange.HttpExchangeCancel))]
    (test.assert-i64-eq script-write-calls 0 "cancel before write")
    (test.assert-true
      (match error.retry-evidence
        [(HttpExchangeNoBytesObserved) true]
        [_ false])
      "untouched transport evidence"))
  (reset-script "" 0)
  (set! script-write-limit 1)
  (set! script-write-event-at 1)
  (match (exchange.exchange-head-step
    (default-start "GET" (body.HttpBodyPlainTransport))
    (exchange.HttpExchangeContinue))
    [(HttpExchangeHeadPending (HttpExchangeWritable) next)
      (let
        [error : exchange.HttpExchangeError
          (head-failure next (exchange.HttpExchangeTimeout))]
        (test.assert-true
          (match error.cause
            [(HttpExchangeTransport (HttpBodyTimeout)) true]
            [_ false])
          "write wait timeout")
        (test.assert-i64-eq script-write-calls 1 "no retry while interrupted"))]
    [_ (io.panic "missing write interest")])
  (reset-script "" 0)
  (set! script-read-event-at 1)
  (match (exchange.exchange-head-step
    (default-start "GET" (body.HttpBodyPlainTransport))
    (exchange.HttpExchangeContinue))
    [(HttpExchangeHeadPending (HttpExchangeAdvance) next)
      (match (exchange.exchange-head-step next (exchange.HttpExchangeContinue))
        [(HttpExchangeHeadPending (HttpExchangeReadable) waiting)
          (let
            [error : exchange.HttpExchangeError
              (head-failure waiting (exchange.HttpExchangeCancel))]
            (test.assert-true
              (match error.phase
                [(HttpExchangeResponseHead) true]
                [_ false])
              "head cancellation phase")
            (test.assert-i64-eq
              script-read-calls
              1
              "head cancellation before further read"))]
        [_ (io.panic "missing read interest")])]
    [_ (io.panic "missing write completion")])
  (reset-script "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi" 0)
  (let
    [error : exchange.HttpExchangeError
      (body-failure
        (final-body
          (advance-head (default-start "GET" (body.HttpBodyPlainTransport)) 0)
          200)
        (exchange.HttpExchangeCancel))]
    (test.assert-i64-eq
      script-read-calls
      1
      "body cancellation before further read")
    (test.assert-i64-eq
      error.counts.response-body-consumed
      0
      "cancel before buffered body")
    (test.assert-true
      (match error.cause
        [(HttpExchangeBodyError detail)
          (match detail.kind
            [(HttpBodyIncomplete (HttpBodyCancelled)) true]
            [_ false])]
        [_ false])
      "body cancellation terminal")))

(define (cleanup-fixtures) : unit
  (reset-script "" 0)
  (with
    ([_adapter
        (script-adapter (body.HttpBodyPlainTransport))
        exchange.close-adapter])
    (test.assert-i64-eq script-close-calls 0 "live unopened adapter"))
  (test.assert-i64-eq script-close-calls 1 "unopened adapter closes once")
  (reset-script "" 0)
  (with
    ([_pending
        (default-start "GET" (body.HttpBodyPlainTransport))
        exchange.exchange-abandon-head])
    (test.assert-i64-eq script-close-calls 0 "live pending head"))
  (test.assert-i64-eq
    (+ script-read-calls script-write-calls)
    0
    "pending drop performs no transfer")
  (test.assert-i64-eq script-close-calls 1 "pending drop closes")
  (reset-script "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc" 0)
  (let
    [output : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 1))]
    (with
      ([_step
          (exchange.exchange-body-step
            (final-body
              (advance-head
                (default-start "GET" (body.HttpBodyPlainTransport))
                0)
              200)
            (exchange.HttpExchangeContinue)
            (byte_buf.as-mut-bytes (&mut output)))
          exchange.exchange-drop-body-step])
      (assert-bytes (byte_buf.as-bytes (& output)) "a")
      (test.assert-i64-eq script-close-calls 0 "live partial body")))
  (test.assert-i64-eq script-close-calls 1 "abandoned partial body closes"))

(define (bounded-io-fixture) : unit
  (reset-script
    "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc"
    (string-length "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n"))
  (set! script-max-offer 3)
  (let
    [limits : exchange.HttpExchangeLimits (exchange.default-exchange-limits)]
    [expected : String "abc"]
    [empty : byte_buf.ByteBuf (byte_buf.new)]
    [output : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 3))]
    (set! limits.io-bytes 3)
    (match (exchange.exchange-body-step
      (final-body
        (advance-head
          (started
            (start
              (open-script (body.HttpBodyPlainTransport))
              "GET"
              (http.headers-append
                (request-headers)
                (header "Content-Length" "0"))
              limits))
          0)
        200)
      (exchange.HttpExchangeContinue)
      (byte_buf.as-mut-bytes (&mut empty)))
      [(HttpExchangeBodyPending (HttpExchangeOutput) stream)
        (set! script-read-event-at (+ script-read-calls 1))
        (match (exchange.exchange-body-step
          stream
          (exchange.HttpExchangeContinue)
          (byte_buf.as-mut-bytes (&mut output)))
          [(HttpExchangeBodyPending (HttpExchangeReadable) next)
            (assert-complete
              (drain
                next
                (byte_buf.str-as-bytes (& expected))
                0
                2
                (exchange.HttpExchangeContinue))
              (- script-wire-length 3)
              3
              false
              false)]
          [_ (io.panic "missing body read interest")])]
      [_ (io.panic "missing body output interest")])))

(define (start-upload
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]
  [frame-cap : i64]) : exchange.HttpExchangeStart
  (let
    [upload-limits : encode.HttpRequestBodyLimits
      (encode.default-request-body-limits)]
    [limits : exchange.HttpExchangeLimits (exchange.default-exchange-limits)]
    (set! upload-limits.max-frame-bytes frame-cap)
    (set! limits.io-bytes script-max-offer)
    (exchange.exchange-start-upload
      (open-script (body.HttpBodyPlainTransport))
      (http.HttpMethod (byte_buf.from-string "POST"))
      (http.HttpRequestTarget (byte_buf.from-string "/"))
      headers
      limits
      (trailer-policy)
      intent
      upload-limits)))

;: Track each transition from a single duplex fixture, including staged versus
;: accepted payload and preservation of coalesced informational/final bytes.
(defstruct UploadDrive
  (steps i64)
  (infos i64)
  (duplex i64)
  (chunked bool))

(define (check-upload-counts
  [counts : (& exchange.HttpExchangeCounts)]
  [chunked : bool]) : unit
  (let
    [wire : i64 (- script-written counts.request-head-accepted)]
    [payload : i64
      (if chunked
        (+
          (lesser
            16
            (if (> wire 4)
              (- wire 4)
              0))
          (if (> wire 25)
            1
            0))
        wire)]
    (test.assert-i64-eq
      counts.request-body-accepted
      wire
      "wire progress after each step")
    (test.assert-i64-eq
      counts.request-payload-accepted
      payload
      "payload progress after each step")
    (test.assert-true
      (>= counts.request-payload-consumed payload)
      "staged before writing")))

(define (drive-upload
  [pending : exchange.HttpExchangePending]
  [payload : (& input bytes)]
  [trailers : (& input http.HttpHeaders)]
  [drive : UploadDrive]) : exchange.HttpExchangeBody
  (let
    [counts : exchange.HttpExchangeCounts
      (exchange.exchange-head-counts (& pending))]
    [length : i64 (byte_buf.bytes-length payload)]
    [old-calls : i64 (+ script-read-calls script-write-calls)]
    [input : (exchange.HttpExchangeUploadInput input)
      (cond
        [(exchange.exchange-upload-finish-accepted? (& pending))
          (exchange.HttpExchangeUploadPoll)]
        [(= counts.request-payload-consumed length)
          (exchange.HttpExchangeUploadFinish trailers)]
        [else
          (exchange.HttpExchangeUploadPush
            (byte_buf.bytes-slice-view
              payload
              counts.request-payload-consumed
              (- length counts.request-payload-consumed)))])]
    (test.assert-true (< drive.steps 1000) "upload makes progress")
    (set! drive.steps (+ drive.steps 1))
    (match (exchange.exchange-upload-step
      pending
      (exchange.HttpExchangeContinue)
      input)
      [(HttpExchangeHeadPending interest next)
        (let
          [next-counts : exchange.HttpExchangeCounts
            (exchange.exchange-head-counts (& next))]
          [calls : i64 (- (+ script-read-calls script-write-calls) old-calls)]
          (test.assert-true (<= calls 1) "at most one transport callback")
          (when
            (!=
              next-counts.request-payload-consumed
              counts.request-payload-consumed)
            (test.assert-i64-eq calls 0 "staging does not write")
            (test.assert-i64-eq
              counts.request-payload-consumed
              counts.request-payload-accepted
              "backpressure consumes no new input until the previous frame drains"))
          (check-upload-counts (& next-counts) drive.chunked)
          (match interest
            [(HttpExchangeDuplex) (set! drive.duplex (+ drive.duplex 1))]
            [_ unit])
          (drive-upload next payload trailers drive))]
      [(HttpExchangeInformational info next)
        (test.assert-i64-eq
          info.status.code
          103
          "incremental informational response")
        (set! drive.infos (+ drive.infos 1))
        (drive-upload next payload trailers drive)]
      [(HttpExchangeResponse stream)
        (test.assert-i64-eq drive.infos 1 "one informational head")
        (test.assert-i64-eq drive.duplex 1 "blocked upload write")
        stream]
      [(HttpExchangeHeadFailed _) (io.panic "upload head failed")])))

(define (checked-upload-response
  [stream : exchange.HttpExchangeBody]
  [chunked : bool]
  [early : bool]) : exchange.HttpExchangeBody
  (let
    [snapshot : exchange.HttpExchangeBodySnapshot
      (exchange.exchange-body-snapshot (& stream))]
    (check-upload-counts (& snapshot.counts) chunked)
    (test.assert-i64-eq
      snapshot.counts.request-payload-consumed
      (if early
        16
        17)
      "payload consumed at final head"))
  (final-body
    stream
    (if early
      413
      204)))

(define (upload-wire-fixture [chunked : bool] [early : bool] [read-limit : i64]) : unit
  (let
    [fixed-head : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 17\r\n\r\n"]
    [chunked-head : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nTrailer: x-check\r\n\r\n"]
    [fixed-wire : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 17\r\n\r\nabcdefghijklmnopq"]
    [chunked-wire : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nTrailer: x-check\r\n\r\n10\r\nabcdefghijklmnop\r\n1\r\nq\r\n0\r\nx-check: v\r\n\r\n"]
    [early-wire : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nTrailer: x-check\r\n\r\n10\r\na"]
    [head-size : i64
      (if chunked
        (string-length chunked-head)
        (string-length fixed-head))]
    [wire : String
      (if early
        early-wire
        (if chunked
          chunked-wire
          fixed-wire))]
    [response : String
      (if early
        "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 413 Too Large\r\nContent-Length: 2\r\n\r\nno"
        "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n")]
    [wire-size : i64 (string-length wire)]
    [response-size : i64 (string-length response)]
    [response-body : String
      (if early
        "no"
        "")]
    [info-size : i64 (string-length "HTTP/1.1 103 Early Hints\r\n\r\n")]
    [payload : String "abcdefghijklmnopq"]
    [headers : http.HttpHeaders (request-headers)]
    [trailers : http.HttpHeaders (http.headers-empty)]
    [intent : http.HttpRequestBodyIntent
      (if chunked
        (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
        (http.HttpRequestBodyFixed 17))]
    (when
      chunked
      (set! headers (http.headers-append headers (header "Trailer" "x-check")))
      (set!
        trailers
        (http.headers-append
          trailers
          (http.HttpHeaderField
            (http.HttpHeaderName (byte_buf.from-string "x-check"))
            (http.HttpHeaderValue (byte_buf.from-string "v"))
            (http.HttpHeaderSensitive)))))
    (reset-script
      response
      (if early
        0
        info-size))
    (set!
      script-max-offer
      (if early
        256
        7))
    (set! script-read-limit read-limit)
    (set! script-write-limit 1)
    (set! script-read-after-bytes (+ head-size 2))
    (set! script-final-after-bytes wire-size)
    ;; Give the fixed upload one blocked read to accept its wire-free finish.
    (unless chunked (set! script-final-blocks 1))
    (set! script-write-event-at (+ head-size 1))
    (assert-complete
      (drain-with-upload
        (checked-upload-response
          (drive-upload
            (started
              (start-upload
                headers
                intent
                (if chunked
                  22
                  4)))
            (byte_buf.str-as-bytes (& payload))
            (& trailers)
            (UploadDrive 0 0 0 chunked))
          chunked
          early)
        (byte_buf.str-as-bytes (& response-body))
        0
        8
        (exchange.HttpExchangeContinue)
        (- wire-size head-size))
      (- response-size (string-length response-body))
      (string-length response-body)
      false
      early)
    (assert-request wire)))

;: Reach producer backpressure with the head sent and no response ready.
(define (await-upload-input [pending : exchange.HttpExchangePending]) : exchange.HttpExchangePending
  (match (exchange.exchange-head-step pending (exchange.HttpExchangeContinue))
    [(HttpExchangeHeadPending (HttpExchangeAdvance) next)
      (await-upload-input next)]
    [(HttpExchangeHeadPending (HttpExchangeUploadInput) next) next]
    [_ (io.panic "expected upload input interest")]))

(define (upload-pending [step : exchange.HttpExchangeHeadStep]) : exchange.HttpExchangePending
  (match step
    [(HttpExchangeHeadPending _ next) next]
    [_ (io.panic "expected pending upload")]))

;: Stage from bytes in a short caller scope and let them go before writing.
(define (stage-two [pending : exchange.HttpExchangePending]) : exchange.HttpExchangePending
  (let
    [payload : String "ab"]
    [input : (exchange.HttpExchangeUploadInput payload)
      (exchange.HttpExchangeUploadPush (byte_buf.str-as-bytes (& payload)))]
    (match (exchange.exchange-upload-step
      pending
      (exchange.HttpExchangeContinue)
      input)
      [(HttpExchangeHeadPending (HttpExchangeAdvance) next)
        (upload-pending
          (exchange.exchange-upload-step
            next
            (exchange.HttpExchangeContinue)
            input))]
      [_ (io.panic "expected staged upload")])))

(define (check-upload-interruption
  [staged : exchange.HttpExchangePending]
  [scenario : i64]) : unit
  (let
    [control : exchange.HttpExchangeControl
      (if (= scenario 1)
        (exchange.HttpExchangeCancel)
        (exchange.HttpExchangeTimeout))]
    [calls : i64 (+ script-read-calls script-write-calls)]
    (match (exchange.exchange-head-step staged control)
      [(HttpExchangeHeadFailed error)
        (test.assert-true
          (match (& error.phase)
            [(HttpExchangeRequestBody) true]
            [_ false])
          "upload interruption phase")
        (test.assert-true
          (match (& error.cause)
            [(HttpExchangeTransport (HttpBodyCancelled)) (= scenario 1)]
            [(HttpExchangeTransport (HttpBodyTimeout)) (= scenario 2)]
            [_ false])
          "upload interruption signal")
        (test.assert-i64-eq
          error.counts.request-payload-consumed
          2
          "interrupted staging")
        (test.assert-i64-eq
          error.counts.request-body-accepted
          0
          "interrupted write")]
      [_ (io.panic "interruption did not fail upload")])
    (test.assert-i64-eq
      (+ script-read-calls script-write-calls)
      calls
      "interrupt before I/O")))

(define (check-upload-terminal
  [pending : exchange.HttpExchangePending]
  [scenario : i64]) : unit
  (cond
    [(= scenario 0) (exchange.exchange-abandon-head (stage-two pending))]
    [(or (= scenario 1) (= scenario 2))
      (check-upload-interruption (stage-two pending) scenario)]
    [(or (= scenario 3) (= scenario 4))
      (set! script-write-event-at (+ script-write-calls 1))
      (set!
        script-write-event
        (if (= scenario 3)
          (exchange.HttpExchangeProgress 3)
          (exchange.HttpExchangeTerminal (body.HttpBodyIoFailure))))
      (match (exchange.exchange-head-step
        (upload-pending
          (exchange.exchange-head-step
            (stage-two pending)
            (exchange.HttpExchangeContinue)))
        (exchange.HttpExchangeContinue))
        [(HttpExchangeHeadFailed error)
          (test.assert-true
            (match (& error.cause)
              [(HttpExchangeInvalidIoCount 3 2) (= scenario 3)]
              [(HttpExchangeTransport (HttpBodyIoFailure)) (= scenario 4)]
              [_ false])
            "write failure signal")
          (test.assert-i64-eq
            error.counts.request-payload-consumed
            2
            "failed staging count")
          (test.assert-i64-eq
            error.counts.request-payload-accepted
            0
            "failed payload write")
          (test.assert-i64-eq
            error.counts.request-body-accepted
            0
            "failed wire write")]
        [_ (io.panic "expected upload write failure")])]
    [else
      (let
        [trailers : http.HttpHeaders
          (if (= scenario 5)
            (http.headers-empty)
            (http.headers-append (http.headers-empty) (header "x-bad" "v")))]
        [input : (exchange.HttpExchangeUploadInput trailers)
          (exchange.HttpExchangeUploadFinish (& trailers))]
        (match (exchange.exchange-upload-step
          (upload-pending
            (exchange.exchange-upload-step
              pending
              (exchange.HttpExchangeContinue)
              input))
          (exchange.HttpExchangeContinue)
          input)
          [(HttpExchangeHeadFailed error)
            (test.assert-true
              (match (& error.cause)
                [(HttpExchangeRequestBodyError failure)
                  (match (& failure.kind)
                    [(HttpRequestBodyFixedIncomplete) (= scenario 5)]
                    [(HttpRequestBodyTrailerRejected _) (= scenario 6)]
                    [_ false])]
                [_ false])
              "encoder failure survives scratch reclamation")
            (test.assert-i64-eq
              error.counts.request-body-accepted
              0
              "failed finish emitted nothing")]
          [_ (io.panic "expected invalid finish failure")]))]))

(define (reject-extra-input
  [pending : exchange.HttpExchangePending]
  [push : bool]) : unit
  (let
    [reads script-read-calls]
    [writes script-write-calls]
    [data : String "x"]
    [trailers (http.headers-empty)]
    (match (exchange.exchange-upload-step
      pending
      (exchange.HttpExchangeContinue)
      (if push
        (exchange.HttpExchangeUploadPush (byte_buf.str-as-bytes (& data)))
        (exchange.HttpExchangeUploadFinish (& trailers))))
      [(HttpExchangeHeadFailed error)
        (test.assert-true
          (match error.cause
            [(HttpExchangeUnexpectedUploadInput) true]
            [_ false])
          "extra input rejected")]
      [_ (io.panic "extra input accepted")])
    (test.assert-i64-eq reads script-read-calls "no read")
    (test.assert-i64-eq writes script-write-calls "no write")
    (test.assert-i64-eq script-close-calls 1 "closed once")))

(define (finish-empty-upload [pending : exchange.HttpExchangePending]) : exchange.HttpExchangePending
  (when
    (exchange.exchange-upload-finish-accepted? (& pending))
    (return pending))
  (let
    [trailers (http.headers-empty)]
    (match (exchange.exchange-upload-step
      pending
      (exchange.HttpExchangeContinue)
      (exchange.HttpExchangeUploadFinish (& trailers)))
      [(HttpExchangeHeadPending _ next) (finish-empty-upload next)]
      [_ (io.panic "expected accepted finish")])))

(define (extra-input-fixture [push : bool]) : unit
  (reset-script "" 0)
  (reject-extra-input
    (started
      (start
        (exchange.exchange-open (script-adapter (body.HttpBodyPlainTransport)))
        "GET"
        (request-headers)
        (exchange.default-exchange-limits)))
    push)
  (reset-script "" 0)
  (set! script-final-after-bytes 256)
  (reject-extra-input
    (finish-empty-upload
      (await-upload-input
        (started
          (start-upload (request-headers) (http.HttpRequestBodyFixed 0) 32))))
    push))

(define (upload-terminal-fixtures) : unit
  (extra-input-fixture false)
  (extra-input-fixture true)
  (reset-script "" 0)
  (match (start-upload
    (http.headers-append (request-headers) (header "Expect" "100-continue"))
    (http.HttpRequestBodyFixed 2)
    8)
    [(HttpExchangeRejected (HttpExchangeUnsupportedExpect) connection)
      (test.assert-i64-eq
        (+ script-read-calls script-write-calls)
        0
        "Expect rejected before I/O")
      (exchange.exchange-close connection)]
    [_ (io.panic "Expect upload was accepted")])
  (for [scenario (iterator.range 0 7)]
    (reset-script "" 0)
    (set! script-final-after-bytes 256)
    (check-upload-terminal
      (await-upload-input
        (started
          (start-upload
            (request-headers)
            (if (= scenario 6)
              (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
              (http.HttpRequestBodyFixed 2))
            32)))
      scenario)
    (test.assert-i64-eq script-close-calls 1 "terminal upload closes once")))

(define (start-source
  [attempt : (source.HttpBodySource input)]
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]
  [frame-cap : i64]) : (exchange.HttpExchangeSourceStart input)
  (let
    [upload-limits : encode.HttpRequestBodyLimits
      (encode.default-request-body-limits)]
    [limits : exchange.HttpExchangeLimits (exchange.default-exchange-limits)]
    (set! upload-limits.max-frame-bytes frame-cap)
    (set! limits.io-bytes script-max-offer)
    (exchange.exchange-start-source
      (open-script (body.HttpBodyPlainTransport))
      (http.HttpMethod (byte_buf.from-string "POST"))
      (http.HttpRequestTarget (byte_buf.from-string "/"))
      headers
      limits
      (trailer-policy)
      intent
      upload-limits
      attempt)))

(define (source-started [result : (exchange.HttpExchangeSourceStart input)]) : (exchange.HttpExchangeSourcePending
    input)
  (match result
    [(HttpExchangeSourceStarted pending) pending]
    [(HttpExchangeSourceRejected _ _ connection)
      (exchange.exchange-close connection)
      (io.panic "source upload rejected")]))

(define (drive-source
  [pending : (exchange.HttpExchangeSourcePending input)]
  [stop : i64]
  [infos : i64]
  [steps-left : i64]) : (exchange.HttpExchangeSourceStep input)
  (test.assert-true (> steps-left 0) "source exchange progress")
  (let
    [counts (exchange.exchange-source-wire-counts (& pending))]
    [progress (exchange.exchange-source-counts (& pending))]
    [calls : i64 (+ script-read-calls script-write-calls)]
    [control : exchange.HttpExchangeControl
      (if (= counts.request-payload-accepted 1)
        (match stop
          [1 (exchange.HttpExchangeCancel)]
          [2 (exchange.HttpExchangeTimeout)]
          [_ (exchange.HttpExchangeContinue)])
        (exchange.HttpExchangeContinue))]
    [next-step (exchange.exchange-source-step pending control)]
    (test.assert-true
      (<= (+ script-read-calls script-write-calls) (+ calls 1))
      "at most one transport call per step")
    (match next-step
      [(HttpExchangeSourcePendingStep interest next)
        (let
          [after (exchange.exchange-source-counts (& next))]
          [wire (exchange.exchange-source-wire-counts (& next))]
          (test.assert-true
            (and
              (>= after.produced wire.request-payload-consumed)
              (>= wire.request-payload-consumed wire.request-payload-accepted))
            "source, encoder and transport progress are independent")
          (when
            (> after.fills progress.fills)
            (test.assert-i64-eq
              progress.produced
              counts.request-payload-consumed
              "previous payload consumed before refill")
            (test.assert-i64-eq
              progress.produced
              counts.request-payload-accepted
              "previous payload accepted before refill"))
          (test.assert-true
            (match interest
              [(HttpExchangeUploadInput) false]
              [_ true])
            "the source exchange supplies its own input"))
        (drive-source next stop infos (- steps-left 1))]
      [(HttpExchangeSourceInformational head next)
        (test.assert-i64-eq head.status.code 103 "checked informational status")
        (test.assert-true (> infos 0) "expected informational response")
        (drive-source next stop (- infos 1) (- steps-left 1))]
      [(HttpExchangeSourceResponse stream report)
        (test.assert-i64-eq infos 0 "all informational responses delivered")
        (exchange.HttpExchangeSourceResponse stream report)]
      [(HttpExchangeSourceFailed error report)
        (exchange.HttpExchangeSourceFailed error report)])))

(define (source-wire-fixture
  [attempt : (source.HttpBodySource input)]
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]
  [expected : String]
  [frame-cap : i64]
  [write-cap : i64]
  [early-at : i64]
  [payload : i64]) : unit
  (let
    [early? : bool (> early-at 0)]
    [info : String "HTTP/1.1 103 Early Hints\r\n\r\n"]
    [wire : String
      (if early?
        "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 413 Too Large\r\nContent-Length: 2\r\n\r\nno"
        "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n")]
    [data : String
      (if early?
        "no"
        "")]
    (reset-script
      wire
      (if early?
        0
        (string-length info)))
    (set!
      script-final-after-bytes
      (if early?
        early-at
        (string-length expected)))
    (set! script-write-limit write-cap)
    (set!
      script-write-event-at
      (if early?
        early-at
        2))
    (unless early? (set! script-final-blocks 4))
    (match (drive-source
      (source-started (start-source attempt headers intent frame-cap))
      0
      1
      512)
      [(HttpExchangeSourceResponse stream report)
        (test.assert-i64-eq
          report.counts.produced
          payload
          "source payload produced")
        (test.assert-i64-eq
          report.counts.finalizes
          (if early?
            0
            1)
          "source finalized exactly once unless interrupted")
        (test.assert-i64-eq report.counts.closes 1 "source closed once")
        (test.assert-true
          (match report.close
            [(HttpBodyClosed) true]
            [_ false])
          "preserved close outcome")
        (let
          [snapshot (exchange.exchange-body-snapshot (& stream))]
          (test.assert-i64-eq
            snapshot.decoded
            0
            "final response body still unread")
          (test.assert-i64-eq
            snapshot.counts.request-payload-accepted
            (if early?
              1
              payload)
            "accepted payload")
          (test.assert-i64-eq
            snapshot.counts.request-payload-consumed
            (if early?
              2
              payload)
            "consumed payload")
          (assert-complete
            (drain-with-upload
              (final-body
                stream
                (if early?
                  413
                  204))
              (byte_buf.str-as-bytes (& data))
              0
              8
              (exchange.HttpExchangeContinue)
              snapshot.counts.request-body-accepted)
            (- script-wire-length (string-length data))
            (string-length data)
            false
            early?))]
      [_ (io.panic "source upload did not reach a response")])
    (test.assert-i64-eq script-close-calls 1 "source exchange closes once")
    (when
      early?
      (test.assert-i64-eq
        script-write-calls
        (+ early-at 1)
        "blocked payload write retried once"))
    (assert-request expected)))

(define source-close-calls : i64
  0)

(define (failure-source-fill [_context : i64] [output : (&mut bytes)]) : source.HttpBodyProducerFill
  (let
    [data (byte_buf.str-as-bytes "hello")]
    (test.assert-i64-eq
      (byte_buf.bytes-mut-length output)
      5
      "source fill offer")
    (for [index (iterator.range 0 5)]
      (byte_buf.bytes-set! output index (byte_buf.bytes-ref data index)))
    (source.HttpBodyProduced 5)))

(define (failure-source-finish [_context : i64]) : source.HttpBodyProducerFinish
  (io.panic "interrupted source must never finalize"))

(define (failure-source-close [context : i64]) : u16
  (test.assert-i64-eq context 17 "source close context")
  (set! source-close-calls (+ source-close-calls 1))
  (cast 73 : u16))

(define source-probe-calls : i64
  0)

(define (cancel-on-probe [stop : i64]) : bool
  (set! source-probe-calls (+ source-probe-calls 1))
  (= source-probe-calls stop))

(define (eof-source-fill [_context : i64] [_output : (&mut bytes)]) : source.HttpBodyProducerFill
  (source.HttpBodyEndReady))

(define (eof-source-finish [_context : i64]) : source.HttpBodyProducerFinish
  ;; A late cancellation must take priority over a callback's failure.
  (source.HttpBodyFinalizeFailure (cast 23 : u16)))

(define (drive-to-source-interruption
  [pending : (exchange.HttpExchangeSourcePending input)]
  [after-eof : exchange.HttpExchangeControl]
  [probe : source.HttpBodyCancellation]
  [steps-left : i64]) : (exchange.HttpExchangeSourceStep input)
  (test.assert-true (> steps-left 0) "source interruption progress")
  (let
    [before (exchange.exchange-source-counts (& pending))]
    [calls : i64 (+ script-read-calls script-write-calls)]
    [next-step
      (match after-eof
        [(HttpExchangeContinue)
          (exchange.exchange-source-step-with-cancellation
            pending
            after-eof
            probe)]
        [_
          (exchange.exchange-source-step
            pending
            (if (= before.fills 1)
              after-eof
              (exchange.HttpExchangeContinue)))])]
    (match next-step
      [(HttpExchangeSourcePendingStep interest next)
        (test.assert-i64-eq
          before.fills
          0
          "the step immediately after EOF must interrupt")
        (let
          [after (exchange.exchange-source-counts (& next))]
          (when
            (> after.fills before.fills)
            (test.assert-true
              (match interest
                [(HttpExchangeAdvance) true]
                [_ false])
              "EOF yields an immediate step")
            (test.assert-i64-eq after.finalizes 0 "EOF retains finalization")
            (test.assert-i64-eq after.closes 0 "EOF retains the source")
            (test.assert-i64-eq
              (+ script-read-calls script-write-calls)
              calls
              "EOF step performs no transport I/O")))
        (drive-to-source-interruption next after-eof probe (- steps-left 1))]
      [(HttpExchangeSourceFailed error report)
        (test.assert-i64-eq
          (+ script-read-calls script-write-calls)
          calls
          "interruption performs no transport I/O")
        (exchange.HttpExchangeSourceFailed error report)]
      [_ (io.panic "source interruption did not stop the exchange")])))

(define (source-callback-interruption-fixture
  [after-eof : exchange.HttpExchangeControl]
  [cancel-at : i64]) : unit
  (reset-script "" 0)
  (set! script-final-after-bytes 256)
  (set! source-close-calls 0)
  (set! source-probe-calls 0)
  (let
    [plan
      (http.HttpRequestPlanChunked
        (http.Http11ChunkedAuthorized)
        (http.header-name-set-empty))]
    [probe
      (unsafe
        (source.body-cancellation-custom cancel-at cancel-on-probe))]
    (match (unsafe
      (source.body-custom
        (source.body-descriptor
          (& plan)
          (source.default-source-limits)
          (http.HttpHeaderSensitive))
        17
        eof-source-fill
        eof-source-finish
        failure-source-close))
      [(HttpBodySourceReady attempt)
        (match (drive-to-source-interruption
          (source-started
            (start-source
              attempt
              (request-headers)
              (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
              32))
          after-eof
          probe
          32)
          [(HttpExchangeSourceFailed error report)
            (test.assert-true
              (match error.phase
                [(HttpExchangeRequestBody) true]
                [_ false])
              "interrupted during upload")
            (test.assert-true
              (match error.cause
                [(HttpExchangeTransport (HttpBodyTimeout))
                  (match after-eof
                    [(HttpExchangeTimeout) true]
                    [_ false])]
                [(HttpExchangeTransport (HttpBodyCancelled))
                  (match after-eof
                    [(HttpExchangeCancel) true]
                    [_ false])]
                [(HttpExchangeSourceError (HttpBodyCanceled)) (> cancel-at 0)]
                [_ false])
              "preserved the primary interruption")
            (test.assert-i64-eq
              report.counts.fills
              (if (= cancel-at 1)
                0
                1)
              "EOF fill calls")
            (test.assert-i64-eq
              report.counts.finalizes
              (if (= cancel-at 4)
                1
                0)
              "finalizer calls")
            (test.assert-i64-eq report.counts.closes 1 "source closes once")
            (test.assert-true
              (match report.close
                [(HttpBodyCloseError 73) true]
                [_ false])
              "preserved the independent source close error")]
          [_ (io.panic "expected an interrupted source exchange")])]
      [_ (io.panic "interruption source rejected")]))
  (test.assert-i64-eq source-probe-calls cancel-at "callback checks")
  (test.assert-i64-eq source-close-calls 1 "producer close called once")
  (test.assert-i64-eq script-close-calls 1 "transport closes once"))

(define (source-failure-fixture [mode : i64]) : unit
  (reset-script "" 0)
  (set! source-close-calls 0)
  (set! script-final-after-bytes 256)
  (set! script-write-limit 1)
  (let
    [plan (http.HttpRequestPlanFixed 5)]
    [prefix : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\nh"]
    (when
      (or (= mode 0) (= mode 3))
      (set! script-write-event-at (+ (string-length prefix) 1))
      (set!
        script-write-event
        (if (= mode 0)
          (exchange.HttpExchangeTerminal (body.HttpBodyIoFailure))
          (exchange.HttpExchangeProgress 0))))
    (match (unsafe
      (source.body-custom
        (source.body-descriptor
          (& plan)
          (source.default-source-limits)
          (http.HttpHeaderSensitive))
        17
        failure-source-fill
        failure-source-finish
        failure-source-close))
      [(HttpBodySourceReady attempt)
        (match (drive-source
          (source-started
            (start-source
              attempt
              (request-headers)
              (http.HttpRequestBodyFixed 5)
              2))
          mode
          0
          512)
          [(HttpExchangeSourceFailed error report)
            (test.assert-true
              (match error.phase
                [(HttpExchangeRequestBody) true]
                [_ false])
              "interrupted in the request body")
            (test.assert-true
              (match error.cause
                [(HttpExchangeTransport (HttpBodyIoFailure)) (= mode 0)]
                [(HttpExchangeTransport (HttpBodyCancelled)) (= mode 1)]
                [(HttpExchangeTransport (HttpBodyTimeout)) (= mode 2)]
                [(HttpExchangeInvalidIoCount 0 1) (= mode 3)]
                [_ false])
              "preserved primary interruption")
            (test.assert-i64-eq
              error.counts.request-payload-accepted
              1
              "one payload byte accepted")
            (test.assert-i64-eq
              error.counts.request-payload-consumed
              2
              "second payload byte remained queued")
            (test.assert-true
              (match error.retry-evidence
                [(HttpExchangeBytesMayBeObserved) true]
                [_ false])
              "accepted prefix remains visible")
            (test.assert-i64-eq
              report.counts.produced
              5
              "source staged five bytes")
            (test.assert-i64-eq
              report.counts.fills
              1
              "no refill beyond partial frame")
            (test.assert-i64-eq
              report.counts.finalizes
              0
              "interruption skips finish")
            (test.assert-i64-eq
              report.counts.closes
              1
              "source records its close")
            (test.assert-true
              (match report.close
                [(HttpBodyCloseError 73) true]
                [_ false])
              "independent source cleanup error")]
          [_ (io.panic "expected an interrupted source exchange")])]
      [_ (io.panic "failure source rejected")])
    (assert-request prefix)
    (test.assert-i64-eq source-close-calls 1 "source closes once")
    (test.assert-i64-eq script-close-calls 1 "failed exchange closes once")))

(define (source-producer-failure-fixture [finish? : bool]) : unit
  (reset-script "" 0)
  (set! script-final-after-bytes 256)
  (let
    [plan (http.HttpRequestPlanFixed 1)]
    [steps : (Array source.HttpBodyScriptStep 1)
      (array
        (if finish?
          (source.HttpBodyScriptRun (cast 97 : u8) 1)
          (source.HttpBodyScriptFailure (cast 17 : u16))))]
    [finish (source.HttpBodyFinalizeFailure (cast 23 : u16))]
    (match (source.body-script
      (source.body-descriptor
        (& plan)
        (source.default-source-limits)
        (http.HttpHeaderSensitive))
      (source.HttpBodyScript (slice-view steps 0 1) (& finish) (cast 73 : u16)))
      [(HttpBodySourceReady attempt)
        (match (drive-source
          (source-started
            (start-source
              attempt
              (request-headers)
              (http.HttpRequestBodyFixed 1)
              1))
          0
          0
          32)
          [(HttpExchangeSourceFailed error report)
            (test.assert-true
              (match error.cause
                [(HttpExchangeSourceError (HttpBodyFillError 17)) (not finish?)]
                [(HttpExchangeSourceError (HttpBodyFinalizeError 23)) finish?]
                [_ false])
              "reported the producer's primary failure")
            (test.assert-i64-eq
              report.counts.finalizes
              (if finish?
                1
                0)
              "finalize call count")
            (test.assert-i64-eq
              error.counts.request-payload-accepted
              (if finish?
                1
                0)
              "accepted prefix survives producer failure")
            (test.assert-i64-eq
              report.counts.closes
              1
              "source retired once on failure")
            (test.assert-true
              (match report.close
                [(HttpBodyCloseError 73) true]
                [_ false])
              "preserved producer cleanup code")]
          [_ (io.panic "producer failure did not stop the exchange")])]
      [_ (io.panic "producer failure fixture setup")]))
  (test.assert-i64-eq script-close-calls 1 "producer failure closes transport"))

(define (source-preflight-fixture [mismatch? : bool]) : unit
  (reset-script "" 0)
  (set! source-close-calls 0)
  (let
    [plan (http.HttpRequestPlanFixed 5)]
    [intent
      (http.HttpRequestBodyFixed
        (if mismatch?
          4
          5))]
    (match (unsafe
      (source.body-custom
        (source.body-descriptor
          (& plan)
          (source.default-source-limits)
          (http.HttpHeaderSensitive))
        17
        failure-source-fill
        failure-source-finish
        failure-source-close))
      [(HttpBodySourceReady attempt)
        (unless
          mismatch?
          (let
            [scratch (byte_buf.from-string "dirty")]
            (test.assert-true
              (match (source.body-fill!
                (&mut attempt)
                (byte_buf.as-mut-bytes (&mut scratch))
                (source.body-cancellation false))
                [(HttpBodyFillOk 5) true]
                [_ false])
              "fixture used the source before adoption")))
        (match (start-source attempt (request-headers) intent 2)
          [(HttpExchangeSourceRejected
            (HttpExchangeInvalidSource)
            report
            connection)
            (test.assert-i64-eq
              report.counts.fills
              (if mismatch?
                0
                1)
              "no source work during preflight")
            (test.assert-i64-eq
              report.counts.finalizes
              0
              "invalid source skips finish")
            (test.assert-i64-eq
              report.counts.closes
              1
              "rejected source closes once")
            (test.assert-true
              (match report.close
                [(HttpBodyCloseError 73) true]
                [_ false])
              "reported preflight close error")
            (test.assert-i64-eq
              (+ script-read-calls script-write-calls script-close-calls)
              0
              "idle connection returned before I/O")
            (exchange.exchange-close connection)]
          [_ (io.panic "invalid source accepted")])]
      [_ (io.panic "failure source rejected")]))
  (test.assert-i64-eq source-close-calls 1 "rejected source callback once")
  (test.assert-i64-eq script-close-calls 1 "caller still owns idle connection"))

(define (prepared-source-fixture) : unit
  (reset-script "HTTP/1.1 204 No Content\r\n\r\n" 0)
  (let
    [payload : String "hello"]
    [head : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\n"]
    [head-size : i64 (string-length head)]
    [want : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\nhello"]
    (set! script-final-after-bytes (string-length want))
    (set! script-final-blocks 1)
    (match (source.body-bytes
      (byte_buf.str-as-bytes (& payload))
      (source.default-source-limits)
      (http.HttpHeaderSensitive))
      [(HttpBodySourceReady attempt)
        (let
          [pending
            (source-started
              (start-source
                attempt
                (request-headers)
                (http.HttpRequestBodyFixed 5)
                2))]
          ;; Simulate a fully written attested head on the adopted transport.
          (match (script-write 17 (byte_buf.str-as-bytes (& head)))
            [(HttpExchangeProgress count)
              (test.assert-i64-eq count head-size "entire head accepted")]
            [_ (io.panic "attested head send failed")])
          (match (unsafe
            (exchange.receive-after-source-send pending head-size))
            [(HttpExchangeSourcePendingStep (HttpExchangeAdvance) next)
              (match (drive-source next 0 0 64)
                [(HttpExchangeSourceResponse stream report)
                  (test.assert-i64-eq
                    report.counts.finalizes
                    1
                    "prepared upload finishes once")
                  (assert-complete
                    (drain-with-upload
                      stream
                      (byte_buf.str-as-bytes "")
                      0
                      8
                      (exchange.HttpExchangeContinue)
                      5)
                    script-wire-length
                    0
                    false
                    false)]
                [_ (io.panic "prepared source response missing")])]
            [_ (io.panic "prepared source did not resume after its head")]))]
      [_ (io.panic "prepared source fixture setup")])
    (assert-request want)
    (test.assert-i64-eq
      script-write-calls
      4
      "already-sent head was not written again")))

(define (abandon-source-fixture) : unit
  (reset-script "" 0)
  (set! source-close-calls 0)
  (let
    [plan (http.HttpRequestPlanFixed 5)]
    (match (unsafe
      (source.body-custom
        (source.body-descriptor
          (& plan)
          (source.default-source-limits)
          (http.HttpHeaderSensitive))
        17
        failure-source-fill
        failure-source-finish
        failure-source-close))
      [(HttpBodySourceReady attempt)
        (with
          ([_pending
              (source-started
                (start-source
                  attempt
                  (request-headers)
                  (http.HttpRequestBodyFixed 5)
                  2))
              exchange.exchange-abandon-source])
          unit)]
      [_ (io.panic "abandoned source fixture setup")]))
  (test.assert-i64-eq source-close-calls 1 "abandoned source closes once")
  (test.assert-i64-eq script-close-calls 1 "abandoned connection closes once")
  (test.assert-i64-eq
    (+ script-read-calls script-write-calls)
    0
    "abandonment performs no I/O"))

(define (source-upload-fixtures) : unit
  (let
    [fixed-head : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\n"]
    [empty-head : String
      "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 0\r\n\r\n"]
    [data : String "hello"]
    [limits (source.default-source-limits)]
    [zero (http.HttpRequestPlanFixed 0)]
    [trailer-name : String "x-check"]
    [names
      (http.header-name-set-add
        (http.header-name-set-empty)
        (byte_buf.str-as-bytes (& trailer-name)))]
    [chunked
      (http.HttpRequestPlanChunked
        (http.Http11ChunkedAuthorized)
        (http.header-name-set-add names (byte_buf.str-as-bytes "x-count")))]
    [steps : (Array source.HttpBodyScriptStep 2)
      (array
        (source.HttpBodyScriptRun (cast 97 : u8) 2)
        (source.HttpBodyScriptRun (cast 98 : u8) 1))]
    [terminal
      (source.HttpBodyProducerTrailers
        (http.headers-append
          (http.headers-append (http.headers-empty) (header "x-count" "3"))
          (http.HttpHeaderField
            (http.HttpHeaderName (byte_buf.from-string "x-check"))
            (http.HttpHeaderValue (byte_buf.from-string "v"))
            (http.HttpHeaderSensitive))))]
    (match (source.body-empty
      (source.body-descriptor (& zero) limits (http.HttpHeaderPublic)))
      [(HttpBodySourceReady attempt)
        (source-wire-fixture
          attempt
          (request-headers)
          (http.HttpRequestBodyFixed 0)
          empty-head
          4
          1
          0
          0)]
      [_ (io.panic "empty body source rejected")])
    (for [stage-cap (iterator.range 1 7)]
      (set! limits.max-fill-bytes stage-cap)
      (for [write-cap (iterator.range 1 6)]
        (match (source.body-bytes
          (byte_buf.str-as-bytes (& data))
          limits
          (http.HttpHeaderPublic))
          [(HttpBodySourceReady attempt)
            (source-wire-fixture
              attempt
              (request-headers)
              (http.HttpRequestBodyFixed 5)
              "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\nhello"
              2
              write-cap
              0
              5)]
          [_ (io.panic "borrowed byte source rejected")])))
    (for [stage-cap (iterator.range 1 6)]
      (set! limits.max-fill-bytes stage-cap)
      (for [write-cap (iterator.range 1 6)]
        (match (source.body-script
          (source.body-descriptor (& chunked) limits (http.HttpHeaderSensitive))
          (source.HttpBodyScript
            (slice-view steps 0 2)
            (& terminal)
            (cast 0 : u16)))
          [(HttpBodySourceReady attempt)
            (source-wire-fixture
              attempt
              (http.headers-append
                (request-headers)
                (header "Trailer" "x-check, x-count"))
              (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
              (if (= stage-cap 1)
                "POST / HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nTrailer: x-check, x-count\r\n\r\n1\r\na\r\n1\r\na\r\n1\r\nb\r\n0\r\nx-count: 3\r\nx-check: v\r\n\r\n"
                "POST / HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nTrailer: x-check, x-count\r\n\r\n2\r\naa\r\n1\r\nb\r\n0\r\nx-count: 3\r\nx-check: v\r\n\r\n")
              32
              write-cap
              0
              3)]
          [_ (io.panic "scripted chunked source rejected")])))
    (set! limits.max-fill-bytes 5)
    (match (source.body-bytes
      (byte_buf.str-as-bytes (& data))
      limits
      (http.HttpHeaderSensitive))
      [(HttpBodySourceReady attempt)
        (source-wire-fixture
          attempt
          (request-headers)
          (http.HttpRequestBodyFixed 5)
          "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\nh"
          2
          1
          (+ (string-length fixed-head) 1)
          5)]
      [_ (io.panic "early-response source rejected")])))

(define (main) : i64
  (layout-fixtures)
  (completion-fixtures)
  (reuse-fixture)
  (failures-fixtures)
  (bad-io-fixture 0 true)
  (bad-io-fixture -1 true)
  (bad-io-fixture 65537 true)
  (bad-io-fixture 0 false)
  (bad-io-fixture -1 false)
  (bad-io-fixture 65537 false)
  (assert-preflight-rejection
    (http.headers-append (request-headers) (header "Expect" "100-continue"))
    "GET"
    1)
  (assert-preflight-rejection (request-headers) "CONNECT" 2)
  (assert-preflight-rejection
    (http.headers-append (request-headers) (header "Connection" "Upgrade"))
    "GET"
    3)
  (assert-preflight-rejection
    (http.headers-append (request-headers) (header "Content-Length" "12"))
    "GET"
    4)
  (interruption-fixtures)
  (cleanup-fixtures)
  (bounded-io-fixture)
  (upload-wire-fixture false false 5)
  (upload-wire-fixture true false 5)
  (upload-wire-fixture true true 256)
  (upload-wire-fixture true true 3)
  (upload-terminal-fixtures)
  (source-upload-fixtures)
  (source-callback-interruption-fixture (exchange.HttpExchangeCancel) 0)
  (source-callback-interruption-fixture (exchange.HttpExchangeTimeout) 0)
  (for [check (iterator.range 1 5)]
    (source-callback-interruption-fixture (exchange.HttpExchangeContinue) check))
  (source-producer-failure-fixture false)
  (source-producer-failure-fixture true)
  (source-preflight-fixture true)
  (source-preflight-fixture false)
  (prepared-source-fixture)
  (abandon-source-fixture)
  (for [mode (iterator.range 0 4)]
    (source-failure-fixture mode))
  42)