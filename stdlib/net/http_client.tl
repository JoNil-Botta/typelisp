;# Public streaming HTTP/1.1 client over plain TCP and verified TLS.
;#
;# A response is a move-only stream. Each `response-read!` consumes the
;# response and returns either the next bytes with the same response, the
;# completion, or a failure. Only a fully read body can return its connection
;# to the pool. `response-abandon!`, dropping a response, a framing or limit
;# error, a timeout, and cancellation close the connection instead. For an
;# explicitly bounded whole-body read see `stdlib.net.http_collect` (#7343).
;#
;# `client-send!` drives a request to its final response. Each approved
;# redirect is a fresh exchange on a connection keyed by its own origin; the
;# previous response is abandoned first. Cross-origin redirects drop
;# credentials, cookies and other origin-scoped fields, downgrades are
;# rejected, and a body is replayed only from an `HttpBodyFactory`. A
;# one-shot body cannot follow a 307/308. Stale pooled connections are
;# retried at most once per exchange and only for replayable bodies. Every
;# phase has a finite deadline, and `query.Capabilities.canceled` cancels
;# work in progress.
;#
;# A 401 is the final response unless the configuration's `auth` is
;# `ClientAuthProvider`, which pairs an `oauth.CredentialProvider` with
;# `oauth.DriverLimits`: at most 16 credential attempts per logical request,
;# a shared step budget and a credential size cap. On a 401 the client parses
;# the challenges and closes that connection before the provider runs. The
;# provider sees only the challenged origin, method, target and parsed
;# challenges, and answers `oauth.Supply` with a `wire.credential` for one
;# challenge, `oauth.Decline` or `oauth.ProviderFailed`. The credential must
;# name the challenged origin and realm. It is written once, on a fresh
;# connection, straight from wiped secret storage, and is never part of the
;# request fields: a redirect after authentication, to the same or another
;# origin, never carries it, and another origin's challenge cannot use it
;# (`auth-scope-mismatch`). A body is sent again only as a fresh producer of
;# its `HttpBodyFactory`. A one-shot body cannot be sent twice, so its 401
;# ends with `auth-body-replay-required` before the provider is asked.
;# Repeated challenges, a declined or failed provider and exhausted attempts
;# end with their `auth-*` reason. A proxy challenge (407 or
;# `Proxy-Authenticate`) is refused, and a caller's `Authorization` or
;# `Proxy-Authorization` field is rejected.
;#
;# ```typelisp
;# (import stdlib.byte_buf)
;# (import stdlib.crypto_secret as secret)
;# (import stdlib.net.http_auth_wire as wire)
;# (import stdlib.net.http_client as client)
;# (import stdlib.net.http_origin_auth as oauth)
;# (import stdlib.net.url)
;# (import stdlib.string)
;#
;# ;; Answer only the origin this credential belongs to, for its first
;# ;; challenge without a realm; decline every other origin.
;# (define (provide [request : (& request (oauth.ProviderRequest r c))]) : oauth.ProviderResult
;#   (let
;#     [text : String "Bearer example-token"]
;#     (match (url.parse-http-url "https://api.example.test/" (url.default-url-limits))
;#       [(HttpUrlOk mine)
;#         (let
;#           [origin : url.HttpOrigin (url.http-url-origin (& mine))]
;#           (if (string.eq (url.http-origin-key request.origin) (url.http-origin-key (& origin)))
;#             (match (secret.bytes-from-bytes
;#               (byte_buf.str-as-bytes (& text))
;#               (string-length text))
;#               [(SecretBytesOk value)
;#                 (oauth.Supply (wire.credential origin 0 false (byte_buf.new) value))]
;#               [(SecretBytesErr _) (oauth.ProviderFailed)])
;#             (oauth.Decline)))]
;#       [(HttpUrlErr _) (oauth.ProviderFailed)])))
;#
;# (define (main) : i64
;#   (let
;#     [config : client.HttpClientConfig (client.default-client-config)]
;#     [limits : oauth.DriverLimits (oauth.default-driver-limits)]
;#     (set! limits.attempts 2)
;#     (set!
;#       config.auth
;#       (client.ClientAuthProvider (oauth.CredentialProvider provide) limits))
;#     (match (client.client-new config)
;#       [(HttpClientReady http) (client.client-close http) 0]
;#       [(HttpClientRejected _) 1])))
;# ```
;#
;# `https` URLs use a default-verifying TLS 1.3 connection: the default
;# configuration trusts the platform store, and `connector.tls-profile-pem`
;# pins explicit anchors. The certificate chain, validity and the URL host
;# are always verified; there is no switch that disables verification.
;# Connections are pooled per origin and TLS configuration, a redirect from
;# `https` to `http` is rejected as a downgrade, and nothing falls back to
;# plaintext. A TLS failure names the `tls-handshake` phase, or
;# `tls-unsupported-certificate` when the server's chain needs an algorithm
;# this client does not implement; a body cut off without close_notify is
;# incomplete and never pooled. A client whose `tls` is
;# `connector.HttpTlsOff` returns `ClientUnsupportedTransport` for `https`
;# without opening a connection. Errors carry categories and canonical origins
;# only.
;#
;# ```typelisp
;# (import stdlib.net.http_client as client)
;# (import stdlib.net.resolver_query as query)
;#
;# ;; Own the response, read it into one reused buffer, and stop only at
;# ;; completion: only a fully read response returns its connection.
;# (define (drain
;#   [http : (&mut client.HttpClient)]
;#   [response : client.HttpClientResponse]
;#   [scratch : (&mut bytes)]
;#   [total : i64]
;#   [cap : query.Capabilities]) : i64
;#   (match (client.response-read! http response scratch cap)
;#     [(ClientReadData count next) (drain http next scratch (+ total count) cap)]
;#     [(ClientReadComplete _) total]
;#     [(ClientReadFailed _) -1]))
;#
;# (define (main) : i64
;#   (match (client.client-new (client.default-client-config))
;#     [(HttpClientReady http) (client.client-close http) 0]
;#     [(HttpClientRejected _) 1]))
;# ```
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_origin_auth as oauth)
(import stdlib.net.http_pool as pool)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_redirect_chain as chain)
(import stdlib.net.http_trailer_policy as trailer_policy)
(import stdlib.net.http_types as http)
(import stdlib.net.resolver)
(import stdlib.net.resolver_query as query)
(import stdlib.net.url)
(import stdlib.str_cat)

;: Origin authentication. With `ClientAuthNone` a 401 is the final
;: response. With `ClientAuthProvider` the client parses the challenges of a
;: 401 and asks `provide` for one credential scoped to the challenged origin
;: and realm. The credential is sent once, in a fresh exchange on a new
;: connection, and wiped. It never enters the request fields, so a later
;: redirect cannot carry it. `oauth.DriverLimits` bounds attempts, steps and
;: credential size.
(defenum HttpClientAuth
  (ClientAuthNone)
  (ClientAuthProvider oauth.CredentialProvider oauth.DriverLimits))

;: Pool, connector deadlines, the TLS mode for `https`, redirect policy,
;: upload limits, the response trailer policy and origin authentication of
;: one client.
(defstruct HttpClientConfig
  (pool pool.HttpPoolConfig)
  (tls connector.HttpTlsMode)
  (redirect redirect.HttpRedirectPolicy)
  (upload encode.HttpRequestBodyLimits)
  (trailers trailer_policy.HttpTrailerPolicy)
  (auth HttpClientAuth))

;: Bounded pooling, verified HTTPS against the platform trust store, at most
;: 20 safe-method redirects, default upload limits, no accepted response
;: trailers and no origin authentication. The trust store is read when an
;: `https` connection needs it.
(define (default-client-config) : HttpClientConfig
  (HttpClientConfig
    (pool.default-pool-config)
    (connector.HttpTlsVerified (connector.tls-profile-system))
    (redirect.default-redirect-policy)
    (encode.default-request-body-limits)
    (trailer_policy.trailer-policy-empty)
    (ClientAuthNone)))

;: The configuration section rejected before any network work.
(defenum HttpClientConfigError
  (ClientInvalidPool)
  (ClientInvalidTls)
  (ClientInvalidRedirect)
  (ClientInvalidUpload)
  (ClientInvalidTrailers)
  (ClientInvalidAuth))

;: A validated client and its connection pool. Closing it closes every idle
;: connection once.
(defstruct HttpClient
  (:cleanup client-close)
  (redirect redirect.HttpRedirectPolicy (:opaque))
  (limits exchange.HttpExchangeLimits (:opaque))
  (upload encode.HttpRequestBodyLimits (:opaque))
  (trailers trailer_policy.HttpTrailerPolicy (:opaque))
  (auth HttpClientAuth (:opaque))
  (pool pool.HttpPool (:opaque) (:owned)))

;: A new client, or the first invalid configuration section.
(defenum HttpClientNew
  (:cleanup drop-client-new)
  (:must-use)
  (HttpClientReady HttpClient (:owned))
  (HttpClientRejected HttpClientConfigError))

;: Whether the authentication limits admit a session.
(define (auth-valid? [auth : (& HttpClientAuth)]) : bool
  (match auth
    [(ClientAuthNone) true]
    [(ClientAuthProvider _ limits) (oauth.driver-limits-valid? limits)]))

;: The limits of one request's authentication session. Without a provider
;: no credential is requested, so the defaults only size an unused session.
(define (session-limits [auth : (& HttpClientAuth)]) : oauth.DriverLimits
  (match auth
    [(ClientAuthProvider _ limits) (clone.deep limits)]
    [(ClientAuthNone) (oauth.default-driver-limits)]))

;: Validate every section of `config`, then create an empty pool.
(define (client-new [config : HttpClientConfig]) : HttpClientNew
  (cond
    [(not (redirect.redirect-policy-valid? (& config.redirect)))
      (HttpClientRejected (ClientInvalidRedirect))]
    [(not (encode.request-body-limits-valid? (& config.upload)))
      (HttpClientRejected (ClientInvalidUpload))]
    [(not (trailer_policy.trailer-policy-valid? (& config.trailers)))
      (HttpClientRejected (ClientInvalidTrailers))]
    [(not (connector.tls-mode-valid? (& config.tls)))
      (HttpClientRejected (ClientInvalidTls))]
    [(not (auth-valid? (& config.auth)))
      (HttpClientRejected (ClientInvalidAuth))]
    [else
      (let
        [limits : exchange.HttpExchangeLimits
          (pool.copy-exchange-limits (& config.pool.exchange))]
        (match (pool.pool-new-with-tls config.pool config.tls)
          [(HttpPoolOk owned)
            (HttpClientReady
              (HttpClient
                config.redirect
                limits
                config.upload
                config.trailers
                config.auth
                owned))]
          [(HttpPoolErr _) (HttpClientRejected (ClientInvalidPool))]))]))

;: Snapshot the pool counters of this client.
(define (client-pool-stats [client : (& HttpClient)]) : pool.HttpPoolStats
  (pool.pool-stats (& client.pool)))

;: A checked request with its URL, method, ordered fields and body framing.
(defstruct HttpClientRequest
  (request redirect.HttpRedirectRequest (:opaque)))

;: Why a request was rejected before any network work. `Authorization` is
;: reserved for the dedicated origin-authentication path and is rejected.
(defenum HttpClientRequestError
  (ClientRequestRejected exchange.HttpExchangeRejection)
  (ClientRequestInvalidFields))

;: A checked request or its rejection.
(defenum HttpClientRequestResult
  (:must-use)
  (HttpClientRequestOk HttpClientRequest)
  (HttpClientRequestRejected HttpClientRequestError))

;: The exchange mode that validates `intent` with the client's upload limits.
(define (request-mode
  [intent : http.HttpRequestBodyIntent]
  [upload : encode.HttpRequestBodyLimits]) : exchange.HttpExchangeRequestMode
  (match intent
    [(HttpRequestBodyNone) (exchange.ExchangeBodyless)]
    [(HttpRequestBodyFixed 0) (exchange.ExchangeEmptyFixed)]
    [_ (exchange.ExchangeUpload intent upload)]))

;: Check a request head under this client's exchange limits. The client
;: generates `Host` from `destination`; `headers` must not contain it. A field
;: marked `HttpHeaderSensitive`, a cookie, or a conditional field stays with
;: its origin on redirect. `intent` must match the body passed to
;: `client-send!`.
(define (client-request
  [client : (& HttpClient)]
  [method : http.HttpMethod]
  [destination : url.HttpUrl]
  [headers : (& http.HttpHeaders)]
  [intent : http.HttpRequestBodyIntent]) : HttpClientRequestResult
  (let
    [count : i64 (+ (http.headers-len headers) 1)]
    [fields : http.HttpHeaders
      (http.headers-append
        (http.headers-empty)
        (redirect.redirect-generated-field
          "host"
          (redirect.redirect-host-value (& destination))))]
    [sources : (__tl_dyn-array redirect.HttpRedirectProvenance)
      (__tl_make-array redirect.HttpRedirectProvenance count)]
    (set!
      (array-ref sources 0)
      (redirect.HttpRedirectProvenance
        (redirect.HttpRedirectGenerated)
        false
        false))
    (for [index (iterator.range 1 count)]
      (http.headers-push!
        (&mut fields)
        (http.clone-http-header-field (http.headers-ref headers (- index 1))))
      (set!
        (array-ref sources index)
        (redirect.HttpRedirectProvenance
          (redirect.HttpRedirectCaller)
          false
          false)))
    (match (exchange.prepare-url-request
      (http.HttpMethod (byte_buf.from-bytes (http.method-bytes (& method))))
      (& destination)
      (http.clone-http-headers (& fields))
      (pool.copy-exchange-limits (& client.limits))
      (trailer_policy.clone-http-trailer-policy (& client.trailers))
      (request-mode intent (pool.copy-upload-limits (& client.upload))))
      [(HttpPreparationRejected reason)
        (HttpClientRequestRejected (ClientRequestRejected reason))]
      [(HttpPrepared prepared)
        (match (redirect.redirect-request
          destination
          method
          (http.clone-http-request-body-plan
            (exchange.prepared-request-plan (& prepared)))
          fields
          (slice-view (& sources) 0 count))
          [(HttpRedirectRequestOk request)
            (HttpClientRequestOk (HttpClientRequest request))]
          [(HttpRedirectProvenanceMismatch)
            (HttpClientRequestRejected (ClientRequestInvalidFields))])])))

;: Finite per-category counts of one logical request. Redirects, stale
;: connection retries and credential attempts never reset one another.
(defstruct HttpClientProgress
  (redirects i64)
  (stale-retries i64)
  (auth-attempts i64))

;: Terminal failure categories. No variant carries a URL path, query, header
;: value, credential or peer-supplied text.
(defenum HttpClientFailure
  (ClientUnsupportedTransport String)
  (ClientInvalidBody)
  (ClientRedirectFailed redirect.HttpRedirectError)
  (ClientAuthFailed wire.AuthFailure)
  (ClientPoolFailed pool.HttpPoolError))

;: A redacted failure and the counts reached before it.
(defstruct HttpClientError
  (failure HttpClientFailure)
  (progress HttpClientProgress))

;: A stable reason token for logs and diagnostics.
(define (client-error-reason [error : (& HttpClientError)]) : String
  (match (& error.failure)
    [(ClientUnsupportedTransport _) "unsupported-transport"]
    [(ClientInvalidBody) "invalid-body"]
    [(ClientRedirectFailed reason)
      (match reason
        [(HttpRedirectInvalidLimits) "redirect-invalid-limits"]
        [(HttpRedirectInvalidRequest) "redirect-invalid-request"]
        [(HttpRedirectLimitReached) "redirect-limit-reached"]
        [(HttpRedirectMultipleLocations) "redirect-multiple-locations"]
        [(HttpRedirectInvalidLocation _) "redirect-invalid-location"]
        [(HttpRedirectDowngrade) "redirect-downgrade"]
        [(HttpRedirectLoop) "redirect-loop"]
        [(HttpRedirectReplayRequired) "redirect-replay-required"]
        [(HttpRedirectInvalidHead _) "redirect-invalid-head"])]
    [(ClientAuthFailed reason)
      (str_cat.str-cat "auth-" (wire.failure-reason reason))]
    [(ClientPoolFailed failure)
      (match failure
        [(PoolTransportError transport)
          (match transport.phase
            [(HttpPhaseConfig) "config"]
            [(HttpPhasePolicy) "policy"]
            [(HttpPhaseDns) "dns"]
            [(HttpPhaseConnect) "connect"]
            [(HttpPhaseTlsHandshake)
              (match transport.kind
                [(TlsUnsupportedCertificate) "tls-unsupported-certificate"]
                [_ "tls-handshake"])]
            [(HttpPhaseRequestWrite) "request-write"]
            [(HttpPhaseResponseHeader) "response-head"]
            [(HttpPhaseResponseBody) "response-body"]
            [(HttpPhaseIdleProbe) "idle-probe"])]
        [(PoolExhausted _) "pool-exhausted"]
        [(ProxyUnsupported _) "proxy-unsupported"]
        [(PoolExchangeRejected _ _) "request-rejected"]
        [(PoolProtocolError _ _) "protocol"]
        [(PoolBodyFactoryError _ _) "body-factory"]
        [(PoolBodyLimitExceeded _ _) "body-limit"])]))

;: Classify a pool failure. `https` without TLS fails closed with its origin
;: only.
(define (pool-failure [failure : pool.HttpPoolError]) : HttpClientFailure
  (match failure
    [(PoolTransportError transport)
      (match transport.kind
        [(UnsupportedTransport) (ClientUnsupportedTransport transport.origin)]
        [_ (ClientPoolFailed (pool.PoolTransportError transport))])]
    [_ (ClientPoolFailed failure)]))

;: Move-only streaming response. Dropping it closes its connection.
(defstruct HttpClientResponse
  (:cleanup close-client-response)
  (progress HttpClientProgress (:opaque))
  (inner pool.HttpPooledResponse (:opaque) (:owned)))

;: Borrow the checked final response head.
(define (response-head [response : (& r HttpClientResponse)]) : (&
    r
    http.HttpResponseHead)
  (pool.pooled-response-head (& response.inner)))

;: Redirect, stale-retry and credential counts used to reach this response.
(define (response-progress [response : (& HttpClientResponse)]) : HttpClientProgress
  (HttpClientProgress
    response.progress.redirects
    response.progress.stale-retries
    response.progress.auth-attempts))

;: Whether the final exchange reused a pooled connection.
(define (response-reused? [response : (& HttpClientResponse)]) : bool
  (pool.pooled-response-reused? (& response.inner)))

;: Borrow the canonical origin that served this response.
(define (response-origin [response : (& r HttpClientResponse)]) : (&
    r
    url.HttpOrigin)
  (pool.pooled-response-origin (& response.inner)))

;: Body completion with its trailers, and whether the connection was pooled.
(defstruct HttpClientCompletion
  (head http.HttpResponseHead)
  (completion body.HttpBodyCompletion)
  (progress HttpClientProgress)
  (pooled? bool))

;: Bytes read with the continuing response, completion, or a failure.
(defenum HttpClientRead
  (:cleanup drop-client-read)
  (:must-use)
  (ClientReadData i64 HttpClientResponse (:owned))
  (ClientReadComplete HttpClientCompletion)
  (ClientReadFailed HttpClientError))

;: Read up to `output`'s length of decoded body bytes. Data may be zero bytes
;: when the transport is not ready. Completion pools the connection when it
;: is reusable.
(define (response-read!
  [client : (&mut HttpClient)]
  [response : HttpClientResponse]
  [output : (&mut bytes)]
  [cap : query.Capabilities]) : HttpClientRead
  (let
    [progress : HttpClientProgress response.progress]
    (match (pool.pool-response-read!
      (&mut client.pool)
      response.inner
      output
      cap)
      [(PoolBodyData count next)
        (ClientReadData count (HttpClientResponse progress next))]
      [(PoolBodyComplete head completion _ pooled?)
        (ClientReadComplete
          (HttpClientCompletion head completion progress pooled?))]
      [(PoolBodyFailed failure)
        (ClientReadFailed (HttpClientError (pool-failure failure) progress))])))

;: Close the response without reading the rest. Its connection is never pooled.
(define (response-abandon!
  [client : (&mut HttpClient)]
  [response : HttpClientResponse]) : unit
  (pool.pool-response-abandon! (&mut client.pool) response.inner))

;: A final response or a terminal failure.
(defenum HttpClientResult
  (:cleanup drop-client-result)
  (:must-use)
  (HttpClientOk HttpClientResponse (:owned))
  (HttpClientFailed HttpClientError))

;: The request body owner. Build `ClientOneShot` from a fresh source and
;: `source.body-one-shot` of its descriptor, and `ClientReplayable` from the
;: factory and capability of `source.HttpBodyFactoryReady`. Only a replayable
;: body can be resent after a 307/308 or a stale pooled connection.
(defenum HttpClientBody
  (:lifetimes input)
  (:cleanup drop-client-body)
  (ClientNoBody)
  (ClientOneShot
    (source.HttpBodySource input)
    (:owned)
    (source.HttpBodyCapability input))
  (ClientReplayable
    (source.HttpBodyFactory input)
    (:owned)
    (source.HttpBodyCapability input)))

;: One exchange's response with the body owner kept for later redirects.
(defenum SendOutcome
  (:must-use)
  (:lifetimes input)
  (:cleanup drop-send-outcome)
  (Sent pool.HttpPooledResponse (:owned) (chain.ChainBodyInput input) (:owned))
  (SendFailed HttpClientFailure (chain.ChainBodyInput input) (:owned)))

;: Copy the request method for a pool call.
(define (copy-method [request : (& redirect.HttpRedirectRequest)]) : http.HttpMethod
  (http.HttpMethod (byte_buf.from-bytes (http.method-bytes (& request.method)))))

;: Copy the checked request fields for a pool call.
(define (copy-fields [request : (& redirect.HttpRedirectRequest)]) : http.HttpHeaders
  (http.clone-http-headers (redirect.redirect-request-headers request)))

;: Send the first exchange. A one-shot source is spent; a factory is kept
;: for replay.
(define (send-initial!
  [client : (&mut HttpClient)]
  [state : (&mut resolver.Resolver)]
  [request : (& redirect.HttpRedirectRequest)]
  [body : (HttpClientBody input)]
  [cap : query.Capabilities]) : (SendOutcome input)
  (match body
    [(ClientNoBody)
      (let
        [empty : byte_buf.ByteBuf (byte_buf.new)]
        [sent : pool.HttpPoolRequestResult
          (match (& request.body-plan)
            [(HttpRequestPlanFixed 0)
              (pool.pool-request-bytes!
                (&mut client.pool)
                state
                (copy-method request)
                (& request.url)
                (copy-fields request)
                (byte_buf.as-bytes (& empty))
                false
                (pool.copy-upload-limits (& client.upload))
                (trailer_policy.clone-http-trailer-policy (& client.trailers))
                cap)]
            [_
              (pool.pool-request!
                (&mut client.pool)
                state
                (copy-method request)
                (& request.url)
                (copy-fields request)
                (trailer_policy.clone-http-trailer-policy (& client.trailers))
                cap)])]
        (match sent
          [(PoolResponseOk response) (Sent response (chain.ChainNoSource))]
          [(PoolResponseErr failure)
            (SendFailed (pool-failure failure) (chain.ChainNoSource))]))]
    [(ClientOneShot attempt capability)
      (match (pool.pool-request-source!
        (&mut client.pool)
        state
        (copy-method request)
        (& request.url)
        (copy-fields request)
        (redirect.body-intent (& request.body-plan))
        (pool.copy-upload-limits (& client.upload))
        (trailer_policy.clone-http-trailer-policy (& client.trailers))
        attempt
        (& capability)
        cap)
        [(PoolSourceResponseOk response _)
          (Sent response (chain.ChainNoSource))]
        [(PoolSourceResponseErr failure _)
          (SendFailed (pool-failure failure) (chain.ChainNoSource))])]
    [(ClientReplayable factory capability)
      (match (pool.pool-request-factory!
        (&mut client.pool)
        state
        (copy-method request)
        (& request.url)
        (copy-fields request)
        (redirect.body-intent (& request.body-plan))
        (pool.copy-upload-limits (& client.upload))
        (trailer_policy.clone-http-trailer-policy (& client.trailers))
        factory
        (& capability)
        cap)
        [(PoolFactoryResponseOk response kept _)
          (Sent response (chain.ChainFactory kept capability))]
        [(PoolFactoryResponseErr failure kept _)
          (SendFailed
            (pool-failure failure)
            (chain.ChainFactory kept capability))])]))

;: Send one approved redirect plan as a fresh exchange. Only the factory
;: whose token the planner approved can replay the body.
(define (send-redirect!
  [client : (&mut HttpClient)]
  [state : (&mut resolver.Resolver)]
  [plan : (& redirect.HttpRedirectExchange)]
  [owner : (chain.ChainBodyInput input)]
  [cap : query.Capabilities]) : (SendOutcome input)
  (match (& plan.body-action)
    [(HttpRedirectBodyReplay _)
      (match owner
        [(ChainFactory factory capability)
          (match (pool.pool-request-redirect-factory!
            (&mut client.pool)
            state
            plan
            (pool.copy-upload-limits (& client.upload))
            (trailer_policy.clone-http-trailer-policy (& client.trailers))
            factory
            (& capability)
            cap)
            [(PoolFactoryResponseOk response kept _)
              (Sent response (chain.ChainFactory kept capability))]
            [(PoolFactoryResponseErr failure kept _)
              (SendFailed
                (pool-failure failure)
                (chain.ChainFactory kept capability))])]
        [(ChainOneShot attempt)
          (SendFailed (ClientInvalidBody) (chain.ChainOneShot attempt))]
        [(ChainNoSource) (SendFailed (ClientInvalidBody) (chain.ChainNoSource))])]
    [_
      (match (pool.pool-request-redirect!
        (&mut client.pool)
        state
        plan
        (trailer_policy.clone-http-trailer-policy (& client.trailers))
        cap)
        [(PoolResponseOk response) (Sent response owner)]
        [(PoolResponseErr failure) (SendFailed (pool-failure failure) owner)])]))

;: Count a transparent stale-connection retry of this exchange.
(define (add-stale
  [progress : HttpClientProgress]
  [response : (& pool.HttpPooledResponse)]) : HttpClientProgress
  (if (pool.pooled-response-retried? response)
    (HttpClientProgress
      progress.redirects
      (+ progress.stale-retries 1)
      progress.auth-attempts)
    progress))

;: Close the body owner and report a terminal failure.
(define (fail
  [owner : (chain.ChainBodyInput input)]
  [failure : HttpClientFailure]
  [progress : HttpClientProgress]) : HttpClientResult
  ;; The failure is already terminal, so it outranks a body close status.
  (let
    [_closed (chain.retire-body owner)]
    (HttpClientFailed (HttpClientError failure progress))))

;: Follow approved redirects from `response` until a final response. With
;: a credential provider, a 401 is answered by `authenticate!`; otherwise it
;: is the final response.
(define (settle!
  [client : (&mut HttpClient)]
  [state : (&mut resolver.Resolver)]
  [session : (&mut oauth.AuthSession)]
  [request : redirect.HttpRedirectRequest]
  [owner : (chain.ChainBodyInput input)]
  [response : pool.HttpPooledResponse]
  [history : redirect.HttpRedirectHistory]
  [before : HttpClientProgress]
  [cap : query.Capabilities]) : HttpClientResult
  (let
    [progress : HttpClientProgress (add-stale before (& response))]
    [decision : redirect.HttpRedirectResult
      (chain.plan-follow
        (& owner)
        (& request)
        (pool.pooled-response-body (& response))
        (& client.redirect)
        (& history))]
    (match decision
      [(HttpDoNotRedirect _)
        (if (and
          (= (pool.pooled-response-head (& response)).status.code 401)
          (match (& client.auth)
            [(ClientAuthProvider _ _) true]
            [(ClientAuthNone) false]))
          (authenticate!
            client
            state
            session
            request
            owner
            response
            history
            progress
            cap)
          ;; The final response stands; the client reports no body close status.
          (let
            [_closed (chain.retire-body owner)]
            (HttpClientOk (HttpClientResponse progress response))))]
      [(HttpRedirectRejected reason)
        (pool.pool-response-abandon! (&mut client.pool) response)
        (fail owner (ClientRedirectFailed reason) progress)]
      [(HttpRedirectFreshExchange plan)
        (pool.pool-response-abandon! (&mut client.pool) response)
        (let
          [followed : HttpClientProgress
            (HttpClientProgress
              (redirect.redirect-count (& plan.history))
              progress.stale-retries
              progress.auth-attempts)]
          (match (send-redirect! client state (& plan) owner cap)
            [(SendFailed failure kept) (fail kept failure followed)]
            [(Sent next kept)
              (settle!
                client
                state
                session
                plan.request
                kept
                next
                plan.history
                followed
                cap)]))])))

;: The cancellation check offered to the provider and the authorizer.
(define (auth-control [cap : query.Capabilities]) : (->
    exchange.HttpExchangeInterest
    exchange.HttpExchangeControl)
  (let
    [canceled cap.canceled]
    (lambda ([_interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
      (if (canceled)
        (exchange.HttpExchangeCancel)
        (exchange.HttpExchangeContinue)))))

;: What the client holds while a retry's replay factory is in the pool:
;: the unchanged body owner, or the capability of the lent factory.
(defenum AuthHeld
  (:lifetimes input)
  (:cleanup drop-auth-held)
  (AuthHeldOwner (chain.ChainBodyInput input) (:owned))
  (AuthHeldCapability (source.HttpBodyCapability input)))

;: Rebuild the body owner from what was held and what the pool handed back.
(define (rejoin [held : (AuthHeld input)] [back : (pool.PoolAuthBody input)]) : (chain.ChainBodyInput
    input)
  (match held
    [(AuthHeldOwner owner)
      (match back
        [(PoolAuthNoBody) owner]
        ;; `split-owner` lends a factory only with `AuthHeldCapability`, so
        ;; nothing reports this close; the kept owner outranks it.
        [(PoolAuthReplay factory)
          (let
            [_closed (source.body-factory-close factory)]
            owner)])]
    [(AuthHeldCapability capability)
      (match back
        [(PoolAuthReplay factory) (chain.ChainFactory factory capability)]
        [(PoolAuthNoBody) (chain.ChainNoSource)])]))

;: The held part of a body owner and the body lent to the pool for a retry.
(defstruct AuthSplit
  (:lifetimes input)
  (:cleanup drop-auth-split)
  (held (AuthHeld input) (:owned))
  (body (pool.PoolAuthBody input) (:owned)))

;: Lend the replay factory when the retry replays the body; otherwise keep
;: the whole owner and send no body.
(define (split-owner [owner : (chain.ChainBodyInput input)] [replay? : bool]) : (AuthSplit
    input)
  (match owner
    [(ChainFactory factory capability)
      (if replay?
        (AuthSplit
          (AuthHeldCapability capability)
          (pool.PoolAuthReplay factory))
        (AuthSplit
          (AuthHeldOwner (chain.ChainFactory factory capability))
          (pool.PoolAuthNoBody)))]
    [(ChainOneShot attempt)
      (AuthSplit
        (AuthHeldOwner (chain.ChainOneShot attempt))
        (pool.PoolAuthNoBody))]
    [(ChainNoSource)
      (AuthSplit (AuthHeldOwner (chain.ChainNoSource)) (pool.PoolAuthNoBody))]))

;: Settle the response to an authenticated retry, or report why it failed.
(define (settle-auth!
  [client : (&mut HttpClient)]
  [state : (&mut resolver.Resolver)]
  [session : (&mut oauth.AuthSession)]
  [request : redirect.HttpRedirectRequest]
  [held : (AuthHeld input)]
  [result : (pool.HttpPoolAuthResult input)]
  [history : redirect.HttpRedirectHistory]
  [progress : HttpClientProgress]
  [cap : query.Capabilities]) : HttpClientResult
  (match result
    [(PoolAuthResponse next back)
      (settle!
        client
        state
        session
        request
        (rejoin held back)
        next
        history
        progress
        cap)]
    [(PoolAuthFailed failure back)
      (fail (rejoin held back) (pool-failure failure) progress)]
    [(PoolAuthStopped reason back)
      (fail (rejoin held back) (ClientAuthFailed reason) progress)]))

;: Answer an unread 401 with at most one credential retry. The challenge is
;: parsed and its connection closed before the provider runs. A supplied
;: credential goes out once in a fresh exchange on a new connection to the
;: challenged origin, with a fresh producer from the replay factory when the
;: request has a body, and the response is settled like any other: a
;: redirect is planned from the public request, so it never carries the
;: credential. A one-shot body cannot be sent again, so its 401 ends the
;: request before the provider is asked.
(define (authenticate!
  [client : (&mut HttpClient)]
  [state : (&mut resolver.Resolver)]
  [session : (&mut oauth.AuthSession)]
  [request : redirect.HttpRedirectRequest]
  [owner : (chain.ChainBodyInput input)]
  [response : pool.HttpPooledResponse]
  [history : redirect.HttpRedirectHistory]
  [progress : HttpClientProgress]
  [cap : query.Capabilities]) : HttpClientResult
  (let
    [action : redirect.HttpRedirectBodyAction
      (match (chain.initial-body-action (& request) (& owner))
        [(InitialBodyAllowed allowed) allowed]
        [(InitialBodyRejected)
          (pool.pool-response-abandon! (&mut client.pool) response)
          (return
            (fail owner (ClientAuthFailed (wire.BodyReplayRequired)) progress))])]
    [replay? : bool
      (match (& action)
        [(HttpRedirectBodyReplay _) true]
        [_ false])]
    (when
      (and
        (not replay?)
        (match (& request.body-plan)
          [(or (HttpRequestPlanNone) (HttpRequestPlanFixed 0)) false]
          [_ true]))
      (pool.pool-response-abandon! (&mut client.pool) response)
      (return
        (fail owner (ClientAuthFailed (wire.BodyReplayRequired)) progress)))
    (let
      [mode : exchange.HttpExchangeRequestMode
        (match (& action)
          [(HttpRedirectBodyEmptyFixed) (exchange.ExchangeEmptyFixed)]
          [(HttpRedirectBodyReplay _)
            (exchange.ExchangeUpload
              (redirect.body-intent (& request.body-plan))
              (pool.copy-upload-limits (& client.upload)))]
          [_ (exchange.ExchangeBodyless)])]
      [control (auth-control cap)]
      [decision : oauth.AuthDecision
        (match (& client.auth)
          [(ClientAuthProvider credentials _)
            (oauth.authorize-with
              session
              (& request)
              (& action)
              mode
              (pool.pool-response-into-challenge! (&mut client.pool) response)
              (& (oauth.AuthProvider credentials control)))]
          [(ClientAuthNone)
            (pool.pool-response-abandon! (&mut client.pool) response)
            (oauth.AuthReject (wire.Declined))])]
      [counted : HttpClientProgress
        (HttpClientProgress
          progress.redirects
          progress.stale-retries
          (oauth.attempt-count session))]
      (match decision
        [(AuthReject reason) (fail owner (ClientAuthFailed reason) counted)]
        [(AuthReturn body)
          (exchange.exchange-abandon-body body)
          (fail owner (ClientAuthFailed (wire.TargetMismatch)) counted)]
        [(AuthRetry frame)
          (let
            [origin : url.HttpOrigin (url.http-url-origin (& request.url))]
            [target : String (url.http-url-request-target (& request.url))]
            [split : (AuthSplit input) (split-owner owner replay?)]
            [held split.held]
            (settle-auth!
              client
              state
              session
              request
              held
              (pool.pool-request-auth-frame!
                (&mut client.pool)
                state
                session
                (& origin)
                (byte_buf.str-as-bytes (& target))
                frame
                split.body
                cap)
              history
              counted
              cap))]))))

;: Check the body owner's capability against the checked request framing.
(define (body-matches-plan?
  [body : (& (HttpClientBody input))]
  [plan : (& http.HttpRequestBodyPlan)]) : bool
  (match body
    [(ClientNoBody)
      (match plan
        [(HttpRequestPlanNone) true]
        [(HttpRequestPlanFixed 0) true]
        [_ false])]
    [(ClientOneShot _ capability)
      (redirect.capability-matches-plan? capability plan)]
    [(ClientReplayable _ capability)
      (redirect.capability-matches-plan? capability plan)]))

;: Close a body owner that was never sent. The caller reports the rejected
;: request, which outranks a close status.
(define (retire-client-body [body : (HttpClientBody input)]) : unit
  (match body
    [(ClientNoBody) unit]
    [(ClientOneShot attempt _)
      (let
        [_closed (source.body-close attempt)]
        unit)]
    [(ClientReplayable factory _)
      (let
        [_closed (source.body-factory-close factory)]
        unit)]))

;: Send `request` with its body owner and return the first final response.
;: The body must match the request framing before any network work.
(define (client-send!
  [client : (&mut HttpClient)]
  [state : (&mut resolver.Resolver)]
  [request : HttpClientRequest]
  [body : (HttpClientBody input)]
  [cap : query.Capabilities]) : HttpClientResult
  (let
    [current : redirect.HttpRedirectRequest request.request]
    [start : HttpClientProgress (HttpClientProgress 0 0 0)]
    (unless
      (body-matches-plan? (& body) (& current.body-plan))
      (retire-client-body body)
      (return (HttpClientFailed (HttpClientError (ClientInvalidBody) start))))
    (let
      [session : oauth.AuthSession
        (match (oauth.new-session (session-limits (& client.auth)))
          [(SessionReady ready) ready]
          [(BadSessionLimits)
            (retire-client-body body)
            (return
              (HttpClientFailed
                (HttpClientError (ClientAuthFailed (wire.InvalidLimits)) start)))])]
      (match (send-initial! client state (& current) body cap)
        [(SendFailed failure kept) (fail kept failure start)]
        [(Sent response kept)
          (settle!
            client
            state
            (&mut session)
            current
            kept
            response
            (redirect.redirect-history-empty)
            start
            cap)]))))