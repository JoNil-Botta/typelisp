;; git_http_transport_core.tl - The #7074 Git fetch session over smart HTTP
;; (#7079).
;;
;; One fetch is two or three HTTP/1.1 exchanges on caller-supplied
;; connections: a `GET <repo>/info/refs?service=git-upload-pack` discovery
;; request sent with `Git-Protocol: version=2`, for an ls-refs session over v2
;; a `POST <repo>/git-upload-pack` carrying the ls-refs request, then one such
;; POST carrying the session's exact-want request. Protocol v2 is used when the
;; server advertises it, otherwise the session's v0/v1 subset; a v0/v1 POST
;; never carries `Git-Protocol`. Statuses, media types and the smart-HTTP
;; service preamble are checked, every body is bounded, and pack bytes are
;; delivered as each sideband packet is decoded.
;;
;; The adapter performs no I/O of its own and no retry: the caller drives
;; `git-http-step` on readiness exactly as an exchange step, and supplies a
;; fresh connection when a response closed the connection the next request
;; needs. Redirects and
;; authentication challenges are typed failures. Errors carry no URL, header
;; or server byte except remote `ERR` text, which the session sanitizes and
;; bounds.
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf_core)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)
(import stdlib.net.url)
(import stdlib.str_cat)
(import stdlib.string)
(import git_object_core as git_object)
(import git_pkt_line_core as pkt)
(import git_protocol_core as proto)

;; --- endpoint ----------------------------------------------------------------
;: The two request URLs derived from one repository URL.
(defstruct GitHttpEndpoint
  (discovery url.HttpUrl)
  (upload-pack url.HttpUrl))

(defenum ResultGitHttpEndpoint
  (:must-use)
  (Ok GitHttpEndpoint)
  (Err))

(define (git-http-service-key? [query : (& query str)]) : bool
  (let
    [count : i64 (string.string-length query)]
    [start : i64 0]
    (for [index (iterator.range 0 (+ count 1))]
      (when
        (or (= index count) (= (cast (string.string-ref query index) : i64) 38))
        (let
          [field : String (string.substring query start (- index start))]
          (when
            (or
              (string.eq (& field) "service")
              (proto.git-protocol-starts-with? (& field) "service="))
            (return true))
          (set! start (+ index 1)))))
    false))

(define (git-http-url-with
  [repository : (& repository url.HttpUrl)]
  [path : String]
  [query : url.UrlPart]) : url.HttpUrl
  (url.HttpUrl
    (url.http-scheme-copy (& repository.scheme))
    (url.url-host-copy (& repository.host))
    repository.port
    path
    query
    (url.UrlPartAbsent)))

;: Derive the discovery and upload-pack URLs. One trailing `/` of the
;: repository path is dropped. An existing query is kept on both requests and
;: `service=git-upload-pack` is appended to the discovery query; a query that
;: already names `service`, or a fragment, is refused. Userinfo cannot reach
;: here: `url.parse-http-url` rejects it.
(define (git-http-endpoint [repository : (& repository url.HttpUrl)]) : ResultGitHttpEndpoint
  (match (& repository.fragment)
    [(UrlPartPresent _) (return (Err))]
    [(UrlPartAbsent) unit])
  (let
    [path : String (string.copy (& repository.path))]
    [count : i64 (string.string-length (& path))]
    (when
      (and
        (> count 0)
        (= (cast (string.string-ref (& path) (- count 1)) : i64) 47))
      (set! path (string.substring (& path) 0 (- count 1))))
    (let
      [service : String "service=git-upload-pack"]
      [discovery-query : url.UrlPart
        (match (& repository.query)
          [(UrlPartAbsent) (url.UrlPartPresent service)]
          [(UrlPartPresent query)
            (when (git-http-service-key? query) (return (Err)))
            (url.UrlPartPresent
              (if (= (string.string-length query) 0)
                service
                (str_cat.str-cat (string.copy query) "&" service)))])]
      (Ok
        (GitHttpEndpoint
          (git-http-url-with
            repository
            (str_cat.str-cat (string.copy (& path)) "/info/refs")
            discovery-query)
          (git-http-url-with
            repository
            (str_cat.str-cat (string.copy (& path)) "/git-upload-pack")
            (url.url-part-copy (& repository.query))))))))

;; --- errors ------------------------------------------------------------------
(defenum GitHttpRequestKind
  (GitHttpDiscovery)
  (GitHttpUploadPack))

;: A transport or HTTP framing failure, without the exchange's bytes.
(defenum GitHttpFault
  (GitHttpFaultEof)
  (GitHttpFaultReset)
  (GitHttpFaultTls)
  (GitHttpFaultIo)
  (GitHttpFaultHead)
  (GitHttpFaultRequestBody)
  (GitHttpFaultBody)
  (GitHttpFaultSuffix))

;: Every failure. Only `GitHttpRemoteFailed` carries server text, sanitized and
;: cut to the session's `max-text-bytes`.
(defenum GitHttpError
  (GitHttpInvalidEndpoint)
  (GitHttpInvalidLimits)
  (GitHttpRequestRejected GitHttpRequestKind)
  (GitHttpRequestLimit)
  (GitHttpRedirect GitHttpRequestKind i64)
  (GitHttpAuthentication GitHttpRequestKind i64)
  (GitHttpStatus GitHttpRequestKind i64)
  (GitHttpMediaType GitHttpRequestKind)
  (GitHttpServicePreamble)
  (GitHttpTrailingResponse)
  (GitHttpBodyLimit GitHttpRequestKind)
  (GitHttpCancelled GitHttpRequestKind)
  (GitHttpTimedOut GitHttpRequestKind)
  (GitHttpFaulted GitHttpRequestKind GitHttpFault)
  (GitHttpProtocol GitHttpRequestKind pkt.GitProtocolError)
  (GitHttpRemoteFailed String))

;; --- limits ------------------------------------------------------------------
;: `exchange` bounds each HTTP head, chunk and I/O call; `upload` frames the
;: POST body. `max-request-bytes` bounds the POST body, and the two body caps
;: bound the advertisement and the whole fetch response.
(defstruct GitHttpLimits
  (exchange exchange.HttpExchangeLimits)
  (upload encode.HttpRequestBodyLimits)
  (max-request-bytes i64)
  (max-discovery-bytes i64)
  (max-response-bytes i64))

(define (git-http-default-limits) : GitHttpLimits
  (GitHttpLimits
    (exchange.default-exchange-limits)
    (encode.default-request-body-limits)
    1048576
    33554432
    4294967296))

;; --- transport ---------------------------------------------------------------
;: The current exchange owner.
(defenum GitHttpStage
  (:cleanup git-http-drop-stage)
  (GitHttpIdle exchange.HttpExchangeConnection (:owned))
  (GitHttpDisconnected)
  (GitHttpHead exchange.HttpExchangePending (:owned))
  (GitHttpBody exchange.HttpExchangeBody (:owned)))

;: Everything but the exchange owner. `request` is the session's POST body
;: once planned; `prefix` holds the first discovery bytes until the preamble
;: is decided; `drain` says the session may hold events not yet taken.
(defstruct GitHttpState
  (endpoint GitHttpEndpoint)
  (session proto.GitSession)
  (limits GitHttpLimits)
  (buffer byte_buf.ByteBuf)
  (trailers http.HttpHeaders)
  (upload bool)
  (planned bool)
  (complete bool)
  (drain bool)
  (preamble bool)
  (request String)
  (received i64)
  (prefix String))

;: One fetch. Dropping it closes its connection.
(defstruct GitHttpTransport
  (:cleanup git-http-abandon)
  (state GitHttpState (:opaque))
  (stage GitHttpStage (:opaque) (:owned)))

;: Wait on `interest` (Advance: step again at once), supply a connection with
;: `git-http-connect`, supply wants with `git-http-want` after the listed
;: `Refs` of an ls-refs session, take one session event, or finish. `Complete` hands
;: back the upload-pack response's connection disposition.
(defenum GitHttpStep
  (:cleanup git-http-drop-step)
  (GitHttpWait exchange.HttpExchangeInterest GitHttpTransport (:owned))
  (GitHttpNeedConnection GitHttpTransport (:owned))
  (GitHttpPack String GitHttpTransport (:owned))
  (GitHttpProgress String GitHttpTransport (:owned))
  (GitHttpShallow git_object.GitObjectId GitHttpTransport (:owned))
  (GitHttpRefs (__tl_dyn-array proto.GitLsRef) GitHttpTransport (:owned))
  (GitHttpNeedWants GitHttpTransport (:owned))
  (GitHttpComplete
    proto.GitFetchFacts
    exchange.HttpExchangeDisposition
    (:owned))
  (GitHttpFailed GitHttpError))

(define (git-http-limits-valid? [limits : (& limits GitHttpLimits)]) : bool
  (and
    (exchange.exchange-limits-valid? (& limits.exchange))
    (encode.request-body-limits-valid? (& limits.upload))
    (> limits.max-request-bytes 0)
    (> limits.max-discovery-bytes 0)
    (> limits.max-response-bytes 0)))

(define (git-http-wait
  [interest : exchange.HttpExchangeInterest]
  [state : GitHttpState]
  [stage : GitHttpStage]) : GitHttpStep
  (GitHttpWait interest (GitHttpTransport state stage)))

(define (git-http-advance [state : GitHttpState] [stage : GitHttpStage]) : GitHttpStep
  (git-http-wait (exchange.HttpExchangeAdvance) state stage))

;: Start a fetch of `session` on an idle `connection` to the endpoint's
;: origin. Invalid limits close the connection.
(define (git-http-start
  [endpoint : GitHttpEndpoint]
  [session : proto.GitSession]
  [limits : GitHttpLimits]
  [connection : exchange.HttpExchangeConnection]) : GitHttpStep
  (unless
    (git-http-limits-valid? (& limits))
    (exchange.exchange-close connection)
    (return (GitHttpFailed (GitHttpInvalidLimits))))
  (let
    [io-bytes : i64 limits.exchange.io-bytes]
    (git-http-advance
      (GitHttpState
        endpoint
        session
        limits
        (byte_buf.from-array (__tl_make-array u8 io-bytes))
        (http.headers-empty)
        false
        false
        false
        false
        false
        ""
        0
        "")
      (GitHttpIdle connection))))

;: The fetch's session, for its validated advertisement and planned facts.
(define (git-http-session [transport : (& GitHttpTransport)]) : (&
    proto.GitSession)
  (& transport.state.session))

;: Give an ls-refs session the wants `GitHttpNeedWants` asked for.
(define (git-http-want
  [transport : GitHttpTransport]
  [wants : (__tl_dyn-array String)]) : GitHttpStep
  (let
    [state : GitHttpState transport.state]
    [stage : GitHttpStage transport.stage]
    (proto.git-session-want! (&mut state.session) wants)
    (set! state.drain true)
    (git-http-advance state stage)))

;: Give the transport the fresh connection `GitHttpNeedConnection` asked for.
(define (git-http-connect
  [transport : GitHttpTransport]
  [connection : exchange.HttpExchangeConnection]) : GitHttpStep
  (let
    [state : GitHttpState transport.state]
    [stage : GitHttpStage transport.stage]
    (git-http-drop-stage stage)
    (git-http-advance state (GitHttpIdle connection))))

(define (git-http-kind [state : (& state GitHttpState)]) : GitHttpRequestKind
  (if state.upload
    (GitHttpUploadPack)
    (GitHttpDiscovery)))

(define (git-http-fault [signal : body.HttpBodyTerminalSignal]) : GitHttpFault
  (match signal
    [(HttpBodyOrderlyEof) (GitHttpFaultEof)]
    [(HttpBodyReset) (GitHttpFaultReset)]
    [(or (HttpBodyTlsCloseNotify) (HttpBodyTlsIncompleteClose)
         (HttpBodyTlsAlert))
      (GitHttpFaultTls)]
    [_ (GitHttpFaultIo)]))

;: Reduce an exchange failure to its category, dropping every wire byte.
(define (git-http-exchange-error
  [kind : GitHttpRequestKind]
  [error : exchange.HttpExchangeError]) : GitHttpError
  (match error.cause
    [(HttpExchangeTransport (HttpBodyCancelled)) (GitHttpCancelled kind)]
    [(HttpExchangeTransport (HttpBodyTimeout)) (GitHttpTimedOut kind)]
    [(HttpExchangeTransport signal)
      (GitHttpFaulted kind (git-http-fault signal))]
    [(HttpExchangeInvalidIoCount _ _) (GitHttpFaulted kind (GitHttpFaultIo))]
    [(or (HttpExchangeHeadError _) (HttpExchangeTooManyInformational)
         (HttpExchangeSwitchingProtocols))
      (GitHttpFaulted kind (GitHttpFaultHead))]
    [(or (HttpExchangeRequestBodyError _) (HttpExchangeSourceError _)
         (HttpExchangeUnexpectedUploadInput))
      (GitHttpFaulted kind (GitHttpFaultRequestBody))]
    [(HttpExchangeUnexpectedSuffix _)
      (GitHttpFaulted kind (GitHttpFaultSuffix))]
    [_ (GitHttpFaulted kind (GitHttpFaultBody))]))

(define (git-http-field [name : String] [value : String]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderValue (byte_buf.from-string value))
    (http.HttpHeaderPublic)))

(define (git-http-headers [target : (& target url.HttpUrl)]) : http.HttpHeaders
  (http.headers-append
    (http.headers-empty)
    (git-http-field "Host" (redirect.redirect-host-value target))))

;: The discovery GET.
(define (git-http-discovery-request [state : (& state GitHttpState)]) : exchange.HttpExchangePreparation
  (exchange.prepare-url-request
    (http.HttpMethod (byte_buf.from-string "GET"))
    (& state.endpoint.discovery)
    (http.headers-append
      (git-http-headers (& state.endpoint.discovery))
      (git-http-field "Git-Protocol" "version=2"))
    (clone.deep state.limits.exchange)
    (policy.trailer-policy-empty)
    (exchange.ExchangeBodyless)))

;: The upload-pack POST. Only a v2 session asks the server for v2 again.
(define (git-http-upload-request [state : (& state GitHttpState)]) : exchange.HttpExchangePreparation
  (let
    [facts : proto.GitFetchFacts (proto.git-session-facts (& state.session))]
    [headers : http.HttpHeaders
      (http.headers-append
        (http.headers-append
          (git-http-headers (& state.endpoint.upload-pack))
          (git-http-field
            "Content-Type"
            "application/x-git-upload-pack-request"))
        (git-http-field "Accept" "application/x-git-upload-pack-result"))]
    (match facts.version
      [(V2)
        (set!
          headers
          (http.headers-append
            headers
            (git-http-field "Git-Protocol" "version=2")))]
      [_ unit])
    (exchange.prepare-url-request
      (http.HttpMethod (byte_buf.from-string "POST"))
      (& state.endpoint.upload-pack)
      headers
      (clone.deep state.limits.exchange)
      (policy.trailer-policy-empty)
      (exchange.ExchangeUpload
        (http.HttpRequestBodyFixed (string.string-length (& state.request)))
        (clone.deep state.limits.upload)))))

;: Open the next request on an idle connection.
(define (git-http-open
  [state : GitHttpState]
  [connection : exchange.HttpExchangeConnection]) : GitHttpStep
  (let
    [prepared : exchange.HttpExchangePreparation
      (if state.upload
        (git-http-upload-request (& state))
        (git-http-discovery-request (& state)))]
    (match prepared
      [(HttpPrepared request)
        (git-http-advance
          state
          (GitHttpHead (exchange.begin-prepared connection request)))]
      [(HttpPreparationRejected _)
        (exchange.exchange-close connection)
        (GitHttpFailed (GitHttpRequestRejected (git-http-kind (& state))))])))

(define (git-http-media-type [value : (& value bytes)]) : String
  (let
    [count : i64 (byte_buf.bytes-length value)]
    [end : i64 0]
    (while (and
      (< end count)
      (!= (cast (byte_buf.bytes-ref value end) : i64) 59))
      (set! end (+ end 1)))
    (let
      [start : i64 0]
      (while (and
        (< start end)
        (git-http-space? (cast (byte_buf.bytes-ref value start) : i64)))
        (set! start (+ start 1)))
      (while (and
        (> end start)
        (git-http-space? (cast (byte_buf.bytes-ref value (- end 1)) : i64)))
        (set! end (- end 1)))
      (let
        [out : buf_core.ByteBufBuilder
          (buf_core.byte-buf-builder-with-capacity (- end start))]
        (for [index (iterator.range start end)]
          (let
            [byte : i64 (cast (byte_buf.bytes-ref value index) : i64)]
            (buf_core.byte-buf-builder-push
              (&mut out)
              (cast
                (if (and (>= byte 65) (<= byte 90))
                  (+ byte 32)
                  byte)
                : u8))))
        (buf_core.byte-buf-builder-finish-string (& out))))))

(define (git-http-space? [byte : i64]) : bool
  (or (= byte 32) (= byte 9)))

;: Exactly one `Content-Type` naming `expected`.
(define (git-http-content-type?
  [head : (& head http.HttpResponseHead)]
  [expected : (& expected str)]) : bool
  (let
    [name : String "content-type"]
    [key : (& name bytes) (byte_buf.str-as-bytes (& name))]
    (when (!= (http.headers-count (& head.headers) key) 1) (return false))
    (let
      [field : (& head http.HttpHeaderField)
        (http.headers-ref
          (& head.headers)
          (http.headers-find (& head.headers) key))]
      [media : String
        (git-http-media-type (http.header-value-bytes (& field.value)))]
      (string.eq (& media) expected))))

(defenum GitHttpVerdict
  (:must-use)
  (GitHttpAccept)
  (GitHttpReject GitHttpError))

;: Status 200, the service's media type, and a declared length within bounds.
(define (git-http-check-head
  [state : (& state GitHttpState)]
  [response : (& response exchange.HttpExchangeBody)]) : GitHttpVerdict
  (let
    [kind : GitHttpRequestKind (git-http-kind state)]
    [head : (& response http.HttpResponseHead)
      (exchange.exchange-response-head response)]
    [code : i64 head.status.code]
    [media : String
      (if state.upload
        "application/x-git-upload-pack-result"
        "application/x-git-upload-pack-advertisement")]
    [limit : i64 (git-http-body-limit state)]
    (cond
      [(and (>= code 300) (<= code 399))
        (GitHttpReject (GitHttpRedirect kind code))]
      [(or (= code 401) (= code 407))
        (GitHttpReject (GitHttpAuthentication kind code))]
      [(!= code 200) (GitHttpReject (GitHttpStatus kind code))]
      [(not (git-http-content-type? head (& media)))
        (GitHttpReject (GitHttpMediaType kind))]
      [else
        (match (exchange.exchange-body-snapshot response).remaining
          [(HttpBodyKnownRemaining length)
            (if (> length limit)
              (GitHttpReject (GitHttpBodyLimit kind))
              (GitHttpAccept))]
          [(HttpBodyUnknownRemaining) (GitHttpAccept)])])))

(define (git-http-body-limit [state : (& state GitHttpState)]) : i64
  (if state.upload
    state.limits.max-response-bytes
    state.limits.max-discovery-bytes))

(define (git-http-response
  [state : GitHttpState]
  [response : exchange.HttpExchangeBody]) : GitHttpStep
  (match (git-http-check-head (& state) (& response))
    [(GitHttpReject error)
      (exchange.exchange-abandon-body response)
      (GitHttpFailed error)]
    [(GitHttpAccept)
      (set! state.received 0)
      (git-http-advance state (GitHttpBody response))]))

(define (git-http-head-result
  [state : GitHttpState]
  [step : exchange.HttpExchangeHeadStep]) : GitHttpStep
  (match step
    [(HttpExchangeHeadPending interest next)
      (git-http-wait interest state (GitHttpHead next))]
    [(HttpExchangeInformational _ next)
      (git-http-advance state (GitHttpHead next))]
    [(HttpExchangeResponse response) (git-http-response state response)]
    [(HttpExchangeHeadFailed error)
      (GitHttpFailed (git-http-exchange-error (git-http-kind (& state)) error))]))

;: Send the request head and, for the POST, the planned body: push the
;: unconsumed suffix, then finish, then poll for the response head.
(define (git-http-head
  [state : GitHttpState]
  [pending : exchange.HttpExchangePending]) : GitHttpStep
  (if state.upload
    (let
      [counts : exchange.HttpExchangeCounts
        (exchange.exchange-head-counts (& pending))]
      [finished : bool (exchange.exchange-upload-finish-accepted? (& pending))]
      [step : exchange.HttpExchangeHeadStep
        (git-http-upload-step (& state) pending counts finished)]
      (git-http-head-result state step))
    (let
      [step : exchange.HttpExchangeHeadStep
        (exchange.exchange-head-step pending (exchange.HttpExchangeContinue))]
      (git-http-head-result state step))))

(define (git-http-upload-step
  [state : (& state GitHttpState)]
  [pending : exchange.HttpExchangePending]
  [counts : exchange.HttpExchangeCounts]
  [finished : bool]) : exchange.HttpExchangeHeadStep
  (let
    [wire : (& state bytes) (byte_buf.str-as-bytes (& state.request))]
    [length : i64 (byte_buf.bytes-length wire)]
    [consumed : i64 counts.request-payload-consumed]
    (cond
      [finished
        (exchange.exchange-upload-step
          pending
          (exchange.HttpExchangeContinue)
          (exchange.HttpExchangeUploadPoll))]
      [(>= consumed length)
        (exchange.exchange-upload-step
          pending
          (exchange.HttpExchangeContinue)
          (exchange.HttpExchangeUploadFinish (& state.trailers)))]
      [else
        (exchange.exchange-upload-step
          pending
          (exchange.HttpExchangeContinue)
          (exchange.HttpExchangeUploadPush
            (byte_buf.bytes-slice-view wire consumed (- length consumed))))])))

;: 0 while the first discovery bytes are a prefix of a smart-HTTP preamble, 1
;: once one is whole, 2 when they cannot be. A v2 server may omit the
;: `# service` header and start with `version 2`; a v0/v1 server may not.
(define git-http-service-preamble : String
  "001e# service=git-upload-pack\n0000")
(define git-http-v2-preamble : String
  "000eversion 2\n")

(define (git-http-preamble-match
  [prefix : (& prefix str)]
  [expected : (& expected str)]) : i64
  (let
    [count : i64 (string.string-length prefix)]
    [need : i64 (string.string-length expected)]
    (for [index
      (iterator.range
        0
        (if (< count need)
          count
          need))]
      (when
        (!= (string.string-ref prefix index) (string.string-ref expected index))
        (return 2)))
    (if (>= count need)
      1
      0)))

(define (git-http-preamble [prefix : (& prefix str)]) : i64
  (let
    [service : i64
      (git-http-preamble-match prefix (& git-http-service-preamble))]
    [v2 : i64 (git-http-preamble-match prefix (& git-http-v2-preamble))]
    (cond
      [(or (= service 1) (= v2 1)) 1]
      [(and (= service 2) (= v2 2)) 2]
      [else 0])))

;: Feed `count` body bytes from the I/O buffer to the session.
(define (git-http-data
  [state : GitHttpState]
  [response : exchange.HttpExchangeBody]
  [count : i64]) : GitHttpStep
  (let
    [kind : GitHttpRequestKind (git-http-kind (& state))]
    [error : GitHttpError (GitHttpInvalidLimits)]
    [failed : bool true]
    (set! state.received (+ state.received count))
    (cond
      [(or (<= count 0) (> count (byte_buf.len (& state.buffer))))
        (set! error (GitHttpFaulted kind (GitHttpFaultIo)))]
      [(> state.received (git-http-body-limit (& state)))
        (set! error (GitHttpBodyLimit kind))]
      [state.planned (set! error (GitHttpTrailingResponse))]
      [else (set! failed false)])
    (when
      failed
      (exchange.exchange-abandon-body response)
      (return (GitHttpFailed error)))
    (let
      [chunk : String
        (byte_buf.bytes-to-string
          (byte_buf.bytes-slice-view
            (byte_buf.as-bytes (& state.buffer))
            0
            count))]
      (unless
        (or state.upload state.preamble)
        (let
          [have : i64 (string.string-length (& state.prefix))]
          [take : i64
            (if (< count (- 34 have))
              count
              (- 34 have))]
          (set!
            state.prefix
            (str_cat.str-cat
              (string.copy (& state.prefix))
              (string.substring (& chunk) 0 take)))
          (let
            [verdict : i64 (git-http-preamble (& state.prefix))]
            (when
              (= verdict 2)
              (exchange.exchange-abandon-body response)
              (return (GitHttpFailed (GitHttpServicePreamble))))
            (when (= verdict 1) (set! state.preamble true)))))
      (proto.git-session-feed! (&mut state.session) (& chunk))
      (set! state.drain true)
      (git-http-advance state (GitHttpBody response)))))

;: The body ended before the session finished: report the session's verdict.
(define (git-http-truncated [state : GitHttpState]) : GitHttpStep
  (let
    [kind : GitHttpRequestKind (git-http-kind (& state))]
    (proto.git-session-end-of-input! (&mut state.session))
    (match (proto.git-session-step! (&mut state.session))
      [(RemoteFailed text) (GitHttpFailed (GitHttpRemoteFailed text))]
      [(Failed error) (GitHttpFailed (GitHttpProtocol kind error))]
      [_ (GitHttpFailed (GitHttpProtocol kind (TruncatedResponse)))])))

;: A response body ended cleanly. A planned request goes next, on the same
;: connection when it stays open.
(define (git-http-end
  [state : GitHttpState]
  [disposition : exchange.HttpExchangeDisposition]) : GitHttpStep
  (cond
    [(and (not state.upload) (not state.preamble))
      (exchange.exchange-drop-disposition disposition)
      (GitHttpFailed (GitHttpServicePreamble))]
    [state.planned
      (set! state.upload true)
      (set! state.planned false)
      (set! state.received 0)
      (match disposition
        [(HttpExchangeReusable connection)
          (git-http-advance state (GitHttpIdle connection))]
        [(HttpExchangeClosed)
          (GitHttpNeedConnection (GitHttpTransport state (GitHttpDisconnected)))])]
    [(and state.upload state.complete)
      (GitHttpComplete (proto.git-session-facts (& state.session)) disposition)]
    [else
      (exchange.exchange-drop-disposition disposition)
      (git-http-truncated state)]))

(define (git-http-body
  [state : GitHttpState]
  [response : exchange.HttpExchangeBody]) : GitHttpStep
  (let
    [step : exchange.HttpExchangeBodyStep
      (exchange.exchange-body-step
        response
        (exchange.HttpExchangeContinue)
        (byte_buf.as-mut-bytes (&mut state.buffer)))]
    (match step
      [(HttpExchangeBodyPending interest next)
        (git-http-wait interest state (GitHttpBody next))]
      [(HttpExchangeBodyData count next) (git-http-data state next count)]
      [(HttpExchangeBodyComplete _ _ _ disposition)
        (git-http-end state disposition)]
      [(HttpExchangeBodyFailed error)
        (GitHttpFailed
          (git-http-exchange-error (git-http-kind (& state)) error))])))

;: The session planned its next request (ls-refs or fetch). The response so
;: far must have ended at the packet that completed it, and the request must
;: fit the bounds. It is sent once the current response body ends.
(define (git-http-planned
  [state : GitHttpState]
  [stage : GitHttpStage]
  [request : String]) : GitHttpStep
  (let
    [facts : proto.GitFetchFacts (proto.git-session-facts (& state.session))]
    (cond
      [(> (pkt.git-pkt-reader-available (& state.session.reader)) 0)
        (git-http-drop-stage stage)
        (GitHttpFailed (GitHttpTrailingResponse))]
      [(or
        (> facts.want-count state.session.limits.max-refs)
        (> (string.string-length (& request)) state.limits.max-request-bytes))
        (git-http-drop-stage stage)
        (GitHttpFailed (GitHttpRequestLimit))]
      [else
        (set! state.request request)
        (set! state.planned true)
        (set! state.drain false)
        (git-http-io state stage)])))

;: Make at most one exchange call for the current stage.
(define (git-http-io [state : GitHttpState] [stage : GitHttpStage]) : GitHttpStep
  (match stage
    [(GitHttpIdle connection) (git-http-open state connection)]
    [(GitHttpDisconnected)
      (GitHttpNeedConnection (GitHttpTransport state (GitHttpDisconnected)))]
    [(GitHttpHead pending) (git-http-head state pending)]
    [(GitHttpBody response) (git-http-body state response)]))

;: Take the next buffered session event, or make I/O progress once it needs
;: more input.
(define (git-http-drain [state : GitHttpState] [stage : GitHttpStage]) : GitHttpStep
  (match (proto.git-session-step! (&mut state.session))
    [(NeedInput)
      (set! state.drain false)
      (git-http-io state stage)]
    [(Send request) (git-http-planned state stage request)]
    [(PackBytes bytes) (GitHttpPack bytes (GitHttpTransport state stage))]
    [(Progress text) (GitHttpProgress text (GitHttpTransport state stage))]
    [(Shallow id) (GitHttpShallow id (GitHttpTransport state stage))]
    [(Refs refs)
      (if (> (pkt.git-pkt-reader-available (& state.session.reader)) 0)
        (begin
          (git-http-drop-stage stage)
          (GitHttpFailed (GitHttpTrailingResponse)))
        (GitHttpRefs refs (GitHttpTransport state stage)))]
    [(NeedWants) (GitHttpNeedWants (GitHttpTransport state stage))]
    [(Complete _)
      (set! state.complete true)
      (set! state.drain false)
      (git-http-io state stage)]
    [(RemoteFailed text)
      (git-http-drop-stage stage)
      (GitHttpFailed (GitHttpRemoteFailed text))]
    [(Failed error)
      (git-http-drop-stage stage)
      (GitHttpFailed (GitHttpProtocol (git-http-kind (& state)) error))]))

;: Advance the fetch by one event or one exchange call. Cancellation and
;: timeout close the current connection at once.
(define (git-http-step
  [transport : GitHttpTransport]
  [control : exchange.HttpExchangeControl]) : GitHttpStep
  (let
    [state : GitHttpState transport.state]
    [stage : GitHttpStage transport.stage]
    [kind : GitHttpRequestKind (git-http-kind (& state))]
    (match control
      [(HttpExchangeCancel)
        (git-http-drop-stage stage)
        (GitHttpFailed (GitHttpCancelled kind))]
      [(HttpExchangeTimeout)
        (git-http-drop-stage stage)
        (GitHttpFailed (GitHttpTimedOut kind))]
      [(HttpExchangeContinue)
        (if state.drain
          (git-http-drain state stage)
          (git-http-io state stage))])))