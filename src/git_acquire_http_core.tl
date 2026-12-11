;; The coordinator's session over smart HTTP(S) (#7079). The caller supplies
;; connections to the repository's origin and answers readiness waits; the
;; coordinator sees only the session's events. Failures keep closed reason
;; codes and drop every URL, header and server byte.
(import git_acquire_core as acquire)
(import git_http_transport_core as gh)
(import git_protocol_core as proto)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.resolver_config)
(import stdlib.net.url)

(defenum Connection
  (:cleanup drop-connection)
  (:must-use)
  (Open exchange.HttpExchangeConnection (:owned))
  (Unavailable acquire.ConnectFault))

(defstruct Link
  (repository url.HttpUrl)
  (limits gh.GitHttpLimits)
  ;; The DNS configuration loaded once for this fetch; every connection
  ;; resolves the origin against it.
  (dns resolver_config.ResolverConfigResult)
  ;; A fresh connection to the repository's origin: the first one, and one
  ;; whenever a response closed the connection the next request needs.
  (connect
    (-> (& url.HttpUrl) (& resolver_config.ResolverConfigResult) Connection))
  ;; Answer one readiness wait.
  (wait (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl))
  ;; Polled between session events and inside pack ingestion.
  (keep-going (-> bool)))

(define (fault [error : gh.GitHttpError]) : acquire.Error
  (match error
    [(GitHttpInvalidEndpoint) (Transport (Refused))]
    [(GitHttpInvalidLimits) (InvalidLimits)]
    [(GitHttpRequestRejected _) (Transport (Framing))]
    [(GitHttpRequestLimit) (RequestLimit)]
    [(GitHttpRedirect _ _) (Transport (Redirect))]
    [(GitHttpAuthentication _ _) (Transport (Authentication))]
    [(GitHttpStatus _ _) (Transport (HttpStatus))]
    [(GitHttpMediaType _) (Transport (Framing))]
    [(GitHttpServicePreamble) (Transport (Framing))]
    [(GitHttpTrailingResponse) (Protocol (TrailingBytes))]
    [(GitHttpBodyLimit _) (WireLimit)]
    [(GitHttpCancelled _) (Cancelled)]
    [(GitHttpTimedOut _) (Transport (TimedOut))]
    [(GitHttpFaulted _ _) (Transport (Io))]
    [(GitHttpProtocol _ error) (Protocol error)]
    [(GitHttpRemoteFailed _) (Remote)]))

(define (next [link : (& Link)] [transport : gh.GitHttpTransport]) : gh.GitHttpStep
  (gh.git-http-step
    transport
    (if (link.keep-going)
      (exchange.HttpExchangeContinue)
      (exchange.HttpExchangeCancel))))

(define (stop [transport : gh.GitHttpTransport] [error : acquire.Error]) : acquire.ResultVerified
  (gh.git-http-abandon transport)
  (Err error))

;; Check the planned fetch once its request left.
(define (planned!
  [fetch : (&mut acquire.Fetch)]
  [transport : (& gh.GitHttpTransport)]
  [report : (&mut acquire.Report)]
  [observe : (-> acquire.Event unit)]) : acquire.Status
  (acquire.planned!
    fetch
    (& (proto.git-session-facts (gh.git-http-session transport)))
    report
    observe))

;; From the selected want to the verified store.
(define (receive
  [link : (& Link)]
  [first : gh.GitHttpStep]
  [fetch : acquire.Fetch]
  [limits : (& acquire.Limits)]
  [report : (&mut acquire.Report)]
  [observe : (-> acquire.Event unit)]) : acquire.ResultVerified
  (let
    [step : gh.GitHttpStep first]
    [open : acquire.Fetch fetch]
    (while true
      (match step
        [(GitHttpWait interest transport)
          (set! step (gh.git-http-step transport (link.wait interest)))]
        [(GitHttpNeedConnection transport)
          (match (link.connect (& link.repository) (& link.dns))
            [(Open connection)
              (set! step (gh.git-http-connect transport connection))]
            [(Unavailable why)
              (gh.git-http-abandon transport)
              (return (Err (Transport (Connect why))))])]
        [(GitHttpNeedWants transport)
          (set!
            step
            (gh.git-http-want transport (acquire.fetch-wants (& open))))]
        [(GitHttpPack bytes transport)
          (match (planned! (&mut open) (& transport) report observe)
            [(Err error) (return (stop transport error))]
            [(Ok) unit])
          (match (acquire.pack! (&mut open) (& bytes) link.keep-going report)
            [(Err error) (return (stop transport error))]
            [(Ok) (set! step (next link transport))])]
        [(GitHttpShallow id transport)
          (match (planned! (&mut open) (& transport) report observe)
            [(Err error) (return (stop transport error))]
            [(Ok) unit])
          (match (acquire.shallow! (&mut open) id)
            [(Err error) (return (stop transport error))]
            [(Ok) (set! step (next link transport))])]
        [(GitHttpProgress _ transport) (set! step (next link transport))]
        [(GitHttpRefs _ transport)
          (return (stop transport (Protocol (UnexpectedPacket))))]
        [(GitHttpComplete facts disposition)
          (match disposition
            [(HttpExchangeReusable connection)
              (exchange.exchange-close connection)]
            [(HttpExchangeClosed) unit])
          (return
            (acquire.complete
              open
              (& facts)
              limits
              link.keep-going
              report
              observe))]
        [(GitHttpFailed error) (return (Err (fault error)))]))
    (gh.git-http-drop-step step)
    (Err (Cancelled))))

;; The listed refs of an ls-refs session, or why the listing stopped.
(defenum Listed
  (:cleanup drop-listed)
  (:must-use)
  (Refs (__tl_dyn-array proto.GitLsRef) gh.GitHttpTransport (:owned))
  (Stopped acquire.Error))

(define (unexpected [transport : gh.GitHttpTransport]) : Listed
  (gh.git-http-abandon transport)
  (Stopped (Protocol (UnexpectedPacket))))

;; Discovery and the ls-refs listing, up to the listed refs or a failure.
(define (list-refs
  [link : (& Link)]
  [request : (& acquire.Request)]
  [limits : gh.GitHttpLimits]) : Listed
  (let
    [session
      (match (acquire.new-session request)
        [(Ok value) value]
        [(Err error) (return (Stopped error))])]
    [endpoint
      (match (gh.git-http-endpoint (& link.repository))
        [(Ok endpoint) endpoint]
        [(Err) (return (Stopped (Transport (Refused))))])]
    [step : gh.GitHttpStep
      (match (link.connect (& link.repository) (& link.dns))
        [(Open connection)
          (gh.git-http-start endpoint session limits connection)]
        [(Unavailable why) (return (Stopped (Transport (Connect why))))])]
    (while true
      (match step
        [(GitHttpWait interest transport)
          (set! step (gh.git-http-step transport (link.wait interest)))]
        [(GitHttpNeedConnection transport)
          (match (link.connect (& link.repository) (& link.dns))
            [(Open connection)
              (set! step (gh.git-http-connect transport connection))]
            [(Unavailable why)
              (gh.git-http-abandon transport)
              (return (Stopped (Transport (Connect why))))])]
        [(GitHttpProgress _ transport) (set! step (next link transport))]
        [(GitHttpRefs refs transport) (return (Refs refs transport))]
        [(GitHttpFailed error) (return (Stopped (fault error)))]
        [(GitHttpPack _ transport) (return (unexpected transport))]
        [(GitHttpShallow _ transport) (return (unexpected transport))]
        [(GitHttpNeedWants transport) (return (unexpected transport))]
        [(GitHttpComplete _ disposition)
          (match disposition
            [(HttpExchangeReusable connection)
              (exchange.exchange-close connection)]
            [(HttpExchangeClosed) unit])
          (return (Stopped (Protocol (UnexpectedPacket))))]))
    (gh.git-http-drop-step step)
    (Stopped (Cancelled))))

;; One fresh fetch: discovery, the ls-refs listing and the exact-want fetch.
(define (fetch
  [link : Link]
  [request : acquire.Request]
  [report : (&mut acquire.Report)]
  [observe : (-> acquire.Event unit)]) : acquire.ResultVerified
  (match (list-refs (& link) (& request) link.limits)
    [(Stopped error) (Err error)]
    [(Refs refs transport)
      (let
        [listed (gh.git-http-session (& transport))]
        (match (acquire.open
          (& request)
          request.limits.pack
          (& listed.advert)
          (& refs)
          report
          observe)
          [(Err error) (stop transport error)]
          [(Ok fetch)
            (receive
              (& link)
              (next (& link) transport)
              fetch
              (& request.limits)
              report
              observe)]))]))

;; A branch or tag pin's commit from discovery and the listing alone: no want
;; and no pack.
(define (resolve
  [link : Link]
  [request : acquire.Request]
  [report : (&mut acquire.Report)]) : acquire.ResultResolved
  (match (list-refs (& link) (& request) link.limits)
    [(Stopped error) (Err error)]
    [(Refs refs transport)
      (let
        [listed (gh.git-http-session (& transport))]
        [result
          (acquire.resolve-listed (& request) (& listed.advert) (& refs) report)]
        (gh.git-http-abandon transport)
        result)]))