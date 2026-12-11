;# Target-neutral HTTP connector with distinct phase deadlines and
;# transport identity keys.
;#
;# Connect an HTTP origin or URL using `stdlib.net.resolver` under the DNS
;# deadline and `stdlib.net.connect.connect-addresses!` under the connect
;# deadline. `connect-origin-tls!` over an `HttpTlsVerified` session then completes a
;# default-verifying TLS 1.3 handshake (`stdlib.net.tls_stream`) for `https`
;# origins under the profile's TLS-handshake deadline. SNI and the reference
;# identity always come from the canonical origin host. There is no switch
;# that disables verification and no plaintext fallback: without TLS
;# (`connect-origin!`, `connect-url!` or `HttpTlsOff`) `https` origins fail
;# closed with `UnsupportedTransport` and no network I/O.
;#
;# A transport identity binds the canonical origin to how it is reached:
;# `plain-tcp` for `http` origins, and for `https` the TLS trust source,
;# validation time, reference identity and ALPN. Pools keyed by it never share
;# a stream across origins or TLS configurations.
;#
;# Errors carry only bounded categories, phase, retry-safety, socket
;# disposition, and the canonical origin (`scheme://host:port`). Paths,
;# queries, headers, credentials and peer-supplied text never appear in
;# `HttpTransportError`.
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.connect)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)
(import stdlib.net.tls_stream as tls)
(import stdlib.net.url)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.x509_trust_system as trust_system)

;: Where a TLS profile takes its trust anchors from.
(defenum HttpTlsTrust
  (HttpTlsSystemTrust)
  (HttpTlsPemTrust byte_buf.ByteBuf))

;: Verified TLS settings for `https` origins: a trust source, the
;: certificate validation time, the TLS-handshake phase deadline and a stable
;: secret-free identity key. Build one with `tls-profile-system` or
;: `tls-profile-pem`. Every profile verifies the chain, validity and server
;: identity.
(defstruct HttpTlsProfile
  (trust HttpTlsTrust (:opaque))
  (trust-key String (:opaque))
  (time tls.ValidationTime (:opaque))
  (handshake-ms i64 (:opaque)))

;: Default TLS-handshake phase deadline in milliseconds.
(define default-tls-handshake-ms : i64
  10000)

;: A checked TLS profile or the reason its trust anchors were rejected.
(defenum HttpTlsProfileResult
  (:must-use)
  (HttpTlsProfileOk HttpTlsProfile)
  (HttpTlsProfileErr tls.TlsConfigError))

;: Trust the platform store, loaded when a connection needs it.
(define (tls-profile-system) : HttpTlsProfile
  (HttpTlsProfile
    (HttpTlsSystemTrust)
    "system"
    (tls.SystemTime)
    default-tls-handshake-ms))

;: Trust exactly the certificates of one PEM bundle. The bundle is checked
;: now; its SHA-256 identifies the trust source in transport identities.
(define (tls-profile-pem [pem : (& bytes)]) : HttpTlsProfileResult
  (match (tls.config-from-pem "http-tls-profile" pem)
    [(ConfigErr error) (HttpTlsProfileErr error)]
    [(ConfigOk _)
      (match (sha256.digest pem)
        [(Sha256FinalizeErr _) (HttpTlsProfileErr (tls.NoTrustAnchors))]
        [(Sha256FinalizeOk digest)
          (HttpTlsProfileOk
            (HttpTlsProfile
              (HttpTlsPemTrust (byte_buf.from-bytes pem))
              (str_cat.str-cat "pem-sha256:" (sha256.to-hex (& digest)))
              (tls.SystemTime)
              default-tls-handshake-ms))])]))

;: Validate certificates at a fixed Unix time in milliseconds instead of the
;: current time. The time is part of the transport identity.
(define (tls-profile-with-validation-time
  [profile : HttpTlsProfile]
  [unix-ms : i64]) : HttpTlsProfile
  (set! profile.time (tls.FixedTime unix-ms))
  profile)

;: Bound the TLS handshake to `ms` milliseconds after TCP connect, within
;: any overall deadline. `ms` must be positive.
(define (tls-profile-with-handshake-ms [profile : HttpTlsProfile] [ms : i64]) : HttpTlsProfile
  (set! profile.handshake-ms ms)
  profile)

;: Build the connection configuration of `profile`: its anchors, ALPN
;: `http/1.1` and its validation time. The system store is read here.
(define (tls-profile-config [profile : (& HttpTlsProfile)]) : tls.TlsConfigResult
  (let
    [alpn : String "http/1.1"]
    [loaded : tls.TlsConfigResult
      (match (& profile.trust)
        [(HttpTlsSystemTrust)
          (tls.config-from-store (trust_system.system-anchors))]
        [(HttpTlsPemTrust pem)
          (tls.config-from-pem "http-tls-profile" (byte_buf.as-bytes pem))])]
    (match loaded
      [(ConfigErr error) (tls.ConfigErr error)]
      [(ConfigOk config)
        (match (tls.config-with-alpn config (byte_buf.str-as-bytes (& alpn)))
          [(ConfigErr error) (tls.ConfigErr error)]
          [(ConfigOk with-alpn)
            (match profile.time
              [(SystemTime) (tls.ConfigOk with-alpn)]
              [(FixedTime ms)
                (tls.ConfigOk (tls.config-with-validation-time with-alpn ms))])])])))

;: TCP transport policy of a connector configuration.
(defenum HttpTransportPolicy
  (HttpPlainTcp))

;: TLS layer for `https` origins: none, so `https` fails closed, or verified
;: TLS with one profile. `http` origins always use plain TCP.
(defenum HttpTlsMode
  (HttpTlsOff)
  (HttpTlsVerified HttpTlsProfile))

;: The TLS server name and reference identity of a canonical origin host.
(define (origin-server-name [host : (& url.UrlHost)]) : String
  (match host
    [(UrlHostName name) (string.copy name)]
    [(UrlHostIpv4 address) (ip.ipv4-to-string (& address))]
    [(UrlHostIpv6 address) (ip.ipv6-to-string (& address))]))

;: Stable, secret-free policy key for one origin: `plain-tcp` for `http`;
;: for `https`, the TLS version, trust source, validation time, reference
;: identity and ALPN. An `https` origin without TLS has no usable policy and
;: gets `unsupported`.
(define (origin-policy-key
  [origin : (& url.HttpOrigin)]
  [mode : (& HttpTlsMode)]) : String
  (match (& origin.scheme)
    [(HttpSchemeHttp) "plain-tcp"]
    [(HttpSchemeHttps)
      (match mode
        [(HttpTlsOff) "unsupported"]
        [(HttpTlsVerified profile)
          (str_cat.str-cat
            "tls13-verified;trust="
            (string.copy profile.trust-key)
            ";time="
            (match profile.time
              [(SystemTime) "system"]
              [(FixedTime ms)
                (str_cat.str-cat "fixed:" (string.int->string ms))])
            ";ref="
            (match (& origin.host)
              [(UrlHostName _) "dns:"]
              [_ "ip:"])
            (origin-server-name (& origin.host))
            ";alpn=http/1.1")])]))

;: Wire framing transport of an origin's scheme.
(define (origin-wire [origin : (& url.HttpOrigin)]) : body.HttpBodyTransport
  (match (& origin.scheme)
    [(HttpSchemeHttp) (body.HttpBodyPlainTransport)]
    [(HttpSchemeHttps) (body.HttpBodyTlsTransport)]))

;: Partition key binding a canonical HTTP origin to the transport policy
;: that reaches it, so pooled connections never cross origins or TLS
;: configurations.
(defstruct HttpTransportIdentity
  (origin-key String (:opaque))
  (policy-key String (:opaque))
  (transport body.HttpBodyTransport (:opaque)))

;: Construct a canonical transport identity for an origin and TLS mode.
(define (transport-identity
  [origin : (& url.HttpOrigin)]
  [mode : (& HttpTlsMode)]) : HttpTransportIdentity
  (HttpTransportIdentity
    (url.http-origin-key origin)
    (origin-policy-key origin mode)
    (origin-wire origin)))

;: Return the canonical origin key (`scheme://host:port`).
(define (transport-identity-origin-key [identity : (& HttpTransportIdentity)]) : String
  (string.copy identity.origin-key))

;: Return the stable connector/transport policy key.
(define (transport-identity-policy-key [identity : (& HttpTransportIdentity)]) : String
  (string.copy identity.policy-key))

;: Return the combined canonical partition key (`policy-key|origin-key`).
(define (transport-identity-key [identity : (& HttpTransportIdentity)]) : String
  (str_cat.str-cat identity.policy-key "|" identity.origin-key))

;: Return the wire transport kind recorded on this identity.
(define (transport-identity-transport [identity : (& HttpTransportIdentity)]) : body.HttpBodyTransport
  (match (& identity.transport)
    [(HttpBodyPlainTransport) (body.HttpBodyPlainTransport)]
    [(HttpBodyTlsTransport) (body.HttpBodyTlsTransport)]))

;: Clone a transport identity into the active arena.
(define (clone-transport-identity [identity : (& HttpTransportIdentity)]) : HttpTransportIdentity
  (HttpTransportIdentity
    (string.copy identity.origin-key)
    (string.copy identity.policy-key)
    (transport-identity-transport identity)))

;: Whether two identities refer to the same canonical origin, policy, and wire transport.
(define (transport-identity-eq?
  [left : (& HttpTransportIdentity)]
  [right : (& HttpTransportIdentity)]) : bool
  (and
    (string.eq left.origin-key right.origin-key)
    (string.eq left.policy-key right.policy-key)
    (match (& left.transport)
      [(HttpBodyPlainTransport)
        (match (& right.transport)
          [(HttpBodyPlainTransport) true]
          [_ false])]
      [(HttpBodyTlsTransport)
        (match (& right.transport)
          [(HttpBodyTlsTransport) true]
          [_ false])])))

;: Optional overall time ceiling across all phases of an operation.
(defenum HttpOverallDeadline
  (HttpNoOverallDeadline)
  (HttpOverallDurationMs i64)
  (HttpOverallAbsoluteMs i64))

;: Distinct phase budgets in milliseconds plus an optional overall ceiling.
;: Every phase duration must be strictly positive.
(defstruct HttpPhaseDeadlines
  (dns-ms i64)
  (connect-ms i64)
  (request-write-ms i64)
  (response-header-ms i64)
  (response-body-idle-ms i64)
  (response-body-overall-ms i64)
  (overall HttpOverallDeadline))

;: Finite default phase deadlines with no extra overall cap.
(define (default-phase-deadlines) : HttpPhaseDeadlines
  (HttpPhaseDeadlines
    5000
    10000
    30000
    30000
    30000
    300000
    (HttpNoOverallDeadline)))

;: Validate that every phase duration is strictly positive and any overall ceiling is valid.
(define (phase-deadlines-valid? [deadlines : (& HttpPhaseDeadlines)]) : bool
  (and
    (> deadlines.dns-ms 0)
    (> deadlines.connect-ms 0)
    (> deadlines.request-write-ms 0)
    (> deadlines.response-header-ms 0)
    (> deadlines.response-body-idle-ms 0)
    (> deadlines.response-body-overall-ms 0)
    (match (& deadlines.overall)
      [(HttpNoOverallDeadline) true]
      [(HttpOverallDurationMs ms) (> ms 0)]
      [(HttpOverallAbsoluteMs ms) (>= ms 0)])))

;: Add a nonnegative delta to a nonnegative monotonic timestamp without overflow.
;: Negative inputs are clamped to zero before addition.
(define (saturating-add-ms [base : i64] [delta : i64]) : i64
  (let
    [limit : i64 9223372036854775807]
    [safe-base : i64
      (if (< base 0)
        0
        base)]
    [safe-delta : i64
      (if (< delta 0)
        0
        delta)]
    (if (> safe-delta (- limit safe-base))
      limit
      (+ safe-base safe-delta))))

;: Return the earlier of two deadlines (`NoDeadline` is unbounded).
(define (earlier-deadline [a : net.NetDeadline] [b : net.NetDeadline]) : net.NetDeadline
  (match a
    [(NoDeadline) b]
    [(Deadline a-ms)
      (match b
        [(NoDeadline) a]
        [(Deadline b-ms)
          (if (< a-ms b-ms)
            a
            b)])]))

;: Anchor the optional overall ceiling at `started-ms`.
(define (resolve-overall-deadline
  [deadlines : (& HttpPhaseDeadlines)]
  [started-ms : i64]) : net.NetDeadline
  (match (& deadlines.overall)
    [(HttpNoOverallDeadline) (net.NoDeadline)]
    [(HttpOverallDurationMs ms)
      (net.Deadline (saturating-add-ms started-ms ms))]
    [(HttpOverallAbsoluteMs ms) (net.Deadline ms)]))

;: Whether `now-ms` has reached or passed `deadline`.
(define (deadline-expired? [now-ms : i64] [deadline : net.NetDeadline]) : bool
  (match deadline
    [(NoDeadline) false]
    [(Deadline limit-ms) (>= now-ms limit-ms)]))

;: Compute the concrete absolute millisecond deadline for one phase, bounded by `overall`.
(define (phase-deadline-at
  [now-ms : i64]
  [phase-ms : i64]
  [overall : net.NetDeadline]) : i64
  (let
    [phase-end : i64 (saturating-add-ms now-ms phase-ms)]
    (match overall
      [(NoDeadline) phase-end]
      [(Deadline overall-ms)
        (if (< overall-ms phase-end)
          overall-ms
          phase-end)])))

;: Build phase `NetLimits` for sending request head and body bytes.
(define (request-write-limits
  [deadlines : (& HttpPhaseDeadlines)]
  [now-ms : i64]
  [overall : net.NetDeadline]
  [canceled : (-> bool)]
  [work : i64]) : net.NetLimits
  (net.NetLimits
    (net.Deadline (phase-deadline-at now-ms deadlines.request-write-ms overall))
    canceled
    work))

;: Build phase `NetLimits` for receiving response status and headers.
(define (response-header-limits
  [deadlines : (& HttpPhaseDeadlines)]
  [now-ms : i64]
  [overall : net.NetDeadline]
  [canceled : (-> bool)]
  [work : i64]) : net.NetLimits
  (net.NetLimits
    (net.Deadline
      (phase-deadline-at now-ms deadlines.response-header-ms overall))
    canceled
    work))

;: Compute the overall response-body deadline anchored when body streaming begins.
(define (response-body-overall-deadline
  [deadlines : (& HttpPhaseDeadlines)]
  [body-started-ms : i64]
  [overall : net.NetDeadline]) : i64
  (phase-deadline-at body-started-ms deadlines.response-body-overall-ms overall))

;: Build phase `NetLimits` for the next response-body read, applying the
;: response-body idle timeout, the response-body overall cap, and any overall cap.
(define (response-body-step-limits
  [deadlines : (& HttpPhaseDeadlines)]
  [now-ms : i64]
  [body-overall-ms : i64]
  [overall : net.NetDeadline]
  [canceled : (-> bool)]
  [work : i64]) : net.NetLimits
  (let
    [body-cap : net.NetDeadline
      (earlier-deadline (net.Deadline body-overall-ms) overall)]
    (net.NetLimits
      (net.Deadline
        (phase-deadline-at now-ms deadlines.response-body-idle-ms body-cap))
      canceled
      work)))

;: Configuration for resolving and connecting HTTP origins.
(defstruct HttpConnectorConfig
  (policy HttpTransportPolicy)
  (family policy.FamilyPolicy)
  (deadlines HttpPhaseDeadlines)
  (address-cap i64)
  (dns-work i64)
  (connect-work i64)
  (io-work i64))

;: Plain-TCP defaults: IPv6-then-IPv4, standard phase deadlines, up to 8 addresses.
(define (default-connector-config) : HttpConnectorConfig
  (HttpConnectorConfig
    (HttpPlainTcp)
    (policy.V6ThenV4)
    (default-phase-deadlines)
    8
    64
    1024
    1024))

;: Whether a TLS mode is usable: a profile's handshake deadline is positive.
(define (tls-mode-valid? [mode : (& HttpTlsMode)]) : bool
  (match mode
    [(HttpTlsOff) true]
    [(HttpTlsVerified profile) (> profile.handshake-ms 0)]))

;: Validate connector bounds before performing DNS or socket work.
(define (connector-config-valid? [config : (& HttpConnectorConfig)]) : bool
  (and
    (phase-deadlines-valid? (& config.deadlines))
    (> config.address-cap 0)
    (>= config.dns-work 0)
    (> config.connect-work 0)
    (> config.io-work 0)))

;: Stage of connection establishment or transport I/O where a failure occurred.
(defenum HttpTransportPhase
  (HttpPhaseConfig)
  (HttpPhasePolicy)
  (HttpPhaseDns)
  (HttpPhaseConnect)
  (HttpPhaseTlsHandshake)
  (HttpPhaseRequestWrite)
  (HttpPhaseResponseHeader)
  (HttpPhaseResponseBody)
  (HttpPhaseIdleProbe))

;: Secret-free failure category. Never carries paths, queries, headers, or credentials.
(defenum HttpTransportErrorKind
  (InvalidConfig)
  (UnapprovedTarget)
  (UnsupportedTransport)
  (DnsInvalidName)
  (DnsNotFound)
  (DnsNoData)
  (DnsFailed)
  (ConnectRefused)
  (ConnectUnreachable)
  (ConnectFailed)
  (AddressCapReached)
  (TimedOut)
  (Canceled)
  (ClockUnavailable)
  (WorkExhausted)
  (TransportUnavailable)
  (IdleClosed)
  (IdleUnexpectedData)
  (TlsTrustUnavailable)
  (TlsUntrusted)
  (TlsUnsupportedCertificate)
  (TlsIdentityMismatch)
  (TlsCertificateInvalid)
  (TlsHandshakeFailed)
  (TlsTruncated)
  (TlsAlertReceived)
  (IoFailed))

;: Whether the failed operation is known not to have transmitted request bytes.
(defenum HttpTransportRetrySafety
  (HttpRetryBeforeRequestBytes)
  (HttpRetryNotSafe)
  (HttpRetryUnknown))

;: Socket disposition recorded when a transport error occurred.
(defenum HttpTransportDisposition
  (HttpDispositionNotOpened)
  (HttpDispositionClosed))

;: Secret-free transport failure carrying only phase, kind, canonical origin,
;: retry-safety, and socket disposition.
(defstruct HttpTransportError
  (phase HttpTransportPhase)
  (kind HttpTransportErrorKind)
  (origin String)
  (retry-safety HttpTransportRetrySafety)
  (disposition HttpTransportDisposition))

;: The error kind of a transport terminal signal. A TLS stream that ended
;: without close_notify is `TlsTruncated`; a fatal alert is `TlsAlertReceived`.
(define (signal-kind [signal : body.HttpBodyTerminalSignal]) : HttpTransportErrorKind
  (match signal
    [(HttpBodyTimeout) (TimedOut)]
    [(HttpBodyCancelled) (Canceled)]
    [(HttpBodyTlsIncompleteClose) (TlsTruncated)]
    [(HttpBodyTlsAlert) (TlsAlertReceived)]
    [_ (IoFailed)]))

;: Translate an exchange failure into a secret-free transport error for a canonical origin.
(define (transport-error-from-exchange
  [origin : (& url.HttpOrigin)]
  [error : (& exchange.HttpExchangeError)]) : HttpTransportError
  (let
    [phase : HttpTransportPhase
      (match (& error.phase)
        [(or (HttpExchangeRequestHead) (HttpExchangeRequestBody))
          (HttpPhaseRequestWrite)]
        [(HttpExchangeResponseHead) (HttpPhaseResponseHeader)]
        [(HttpExchangeResponseBody) (HttpPhaseResponseBody)])]
    [kind : HttpTransportErrorKind
      (match (& error.cause)
        [(HttpExchangeTransport signal) (signal-kind signal)]
        [(HttpExchangeBodyError body-error)
          (match (& body-error.kind)
            [(HttpBodyIncomplete signal) (signal-kind signal)]
            [_ (IoFailed)])]
        [(HttpExchangeSourceError source-error)
          (match source-error
            [(HttpBodyCanceled) (Canceled)]
            [_ (IoFailed)])]
        [_ (IoFailed)])]
    [retry-safety : HttpTransportRetrySafety
      (match (& kind)
        [(Canceled) (HttpRetryNotSafe)]
        [_
          (match (& phase)
            [(HttpPhaseResponseBody) (HttpRetryNotSafe)]
            [_
              (match (& error.retry-evidence)
                [(HttpExchangeNoBytesObserved) (HttpRetryBeforeRequestBytes)]
                [(HttpExchangeBytesMayBeObserved) (HttpRetryUnknown)])])])]
    (HttpTransportError
      phase
      kind
      (url.http-origin-key origin)
      retry-safety
      (HttpDispositionClosed))))

;: Monotonic millisecond timestamps recorded while establishing a connection.
(defstruct HttpConnectTimestamps
  (started-ms i64)
  (dns-completed-ms i64)
  (connected-ms i64)
  (overall-deadline net.NetDeadline))

;: Move-only owner of a newly connected HTTP transport and its attested metadata.
(defstruct HttpConnectedStream
  (:cleanup close-connected-stream)
  (connection exchange.HttpExchangeConnection (:opaque) (:owned))
  (peer net.SocketAddr (:opaque))
  (origin url.HttpOrigin (:opaque))
  (identity HttpTransportIdentity (:opaque))
  (timestamps HttpConnectTimestamps (:opaque)))

;: Result of connecting to an HTTP origin.
(defenum HttpConnectResult
  (:must-use)
  (:cleanup drop-connect-result)
  (HttpConnectOk HttpConnectedStream (:owned))
  (HttpConnectErr HttpTransportError))

;: Copy a borrowed HTTP origin into the active arena.
(define (copy-origin [origin : (& url.HttpOrigin)]) : url.HttpOrigin
  (url.HttpOrigin
    (url.http-scheme-copy (& origin.scheme))
    (url.url-host-copy (& origin.host))
    origin.port))

;: Copy a borrowed socket address into a detached value.
(define (copy-socket-addr [peer : (& net.SocketAddr)]) : net.SocketAddr
  (match peer
    [(V4 v4)
      (net.V4
        (net.SocketAddrV4 (ip.Ipv4Addr (ip.ipv4-octets (& v4.address))) v4.port))]
    [(V6 v6)
      (net.V6
        (net.SocketAddrV6
          (ip.Ipv6Addr (ip.ipv6-octets (& v6.address)))
          v6.port
          v6.scope-id))]))

;: Copy a borrowed deadline into a detached value.
(define (copy-deadline [deadline : (& net.NetDeadline)]) : net.NetDeadline
  (match deadline
    [(NoDeadline) (net.NoDeadline)]
    [(Deadline ms) (net.Deadline ms)]))

;: Return the concrete peer socket address reached by this connection.
(define (connected-stream-peer [stream : (& HttpConnectedStream)]) : net.SocketAddr
  (copy-socket-addr (& stream.peer)))

;: Borrow the canonical HTTP origin attested by this connected stream.
(define (connected-stream-origin [stream : (& s HttpConnectedStream)]) : (&
    s
    url.HttpOrigin)
  (& stream.origin))

;: Borrow the transport identity attested by this connected stream.
(define (connected-stream-identity [stream : (& s HttpConnectedStream)]) : (&
    s
    HttpTransportIdentity)
  (& stream.identity))

;: Return the connection establishment timestamps and overall deadline.
(define (connected-stream-timestamps [stream : (& HttpConnectedStream)]) : HttpConnectTimestamps
  (HttpConnectTimestamps
    stream.timestamps.started-ms
    stream.timestamps.dns-completed-ms
    stream.timestamps.connected-ms
    (copy-deadline (& stream.timestamps.overall-deadline))))

;: Return the wire transport kind of the connected stream.
(define (connected-stream-transport [stream : (& HttpConnectedStream)]) : body.HttpBodyTransport
  (exchange.exchange-connection-transport (& stream.connection)))

;: Update the phase I/O limits on the underlying connection before starting an exchange.
(define (connected-stream-set-limits!
  [stream : (&mut HttpConnectedStream)]
  [limits : net.NetLimits]) : unit
  (exchange.exchange-connection-set-limits! (&mut stream.connection) limits))

;: Consume the connected stream wrapper and transfer ownership of its idle connection.
(define (connected-stream-into-connection [stream : HttpConnectedStream]) : exchange.HttpExchangeConnection
  stream.connection)

;: Check that a request target is a valid non-empty origin-form path[?query]
;: containing only visible ASCII bytes and never a `#` fragment delimiter.
(define (origin-form-target-valid? [target : (& bytes)]) : bool
  (let
    [n : i64 (byte_buf.bytes-length target)]
    (when (or (<= n 0) (!= (byte_buf.bytes-ref target 0) 47)) (return false))
    (for [index (iterator.range 0 n)]
      (let
        [b : i64 (cast (byte_buf.bytes-ref target index) : i64)]
        (when (or (< b 33) (> b 126) (= b 35)) (return false))))
    true))

;: Verify that a #7183 redirect plan carries an intact approval matching its
;: public origin and request target.
(define (redirect-plan-origin-valid? [plan : (& redirect.HttpRedirectExchange)]) : bool
  (wire.approved-redirect? plan))

;: Verify that a connected stream's attested origin and transport policy match.
(define (connected-stream-matches-origin?
  [stream : (& HttpConnectedStream)]
  [origin : (& url.HttpOrigin)]
  [mode : (& HttpTlsMode)]) : bool
  (let
    [expected : HttpTransportIdentity (transport-identity origin mode)]
    (transport-identity-eq? (& stream.identity) (& expected))))

;: Verify that a connected stream matches an approved #7183 redirect plan.
(define (connected-stream-matches-redirect?
  [stream : (& HttpConnectedStream)]
  [plan : (& redirect.HttpRedirectExchange)]
  [mode : (& HttpTlsMode)]) : bool
  (and
    (redirect-plan-origin-valid? plan)
    (connected-stream-matches-origin? stream (& plan.origin) mode)))

;: Verify that a connected stream matches a #7339 origin-auth target `(origin, target)`.
(define (connected-stream-matches-auth-target?
  [stream : (& HttpConnectedStream)]
  [origin : (& url.HttpOrigin)]
  [target : (& bytes)]
  [mode : (& HttpTlsMode)]) : bool
  (and
    (origin-form-target-valid? target)
    (connected-stream-matches-origin? stream origin mode)))

;: Format the canonical URL identity attestation (`origin-key + target`) matching
;: `url.http-url-identity-key` and `exchange.prepared-destination-matches?`.
;: Returns `""` when `target` is not valid origin-form.
(define (connected-stream-destination-key
  [stream : (& HttpConnectedStream)]
  [target : (& bytes)]) : String
  (transport-destination-key (& stream.identity) target))

;: The same attestation for a connection of `identity`, such as a pool lease.
(define (transport-destination-key
  [identity : (& HttpTransportIdentity)]
  [target : (& bytes)]) : String
  (if (origin-form-target-valid? target)
    (str_cat.str-cat
      (transport-identity-origin-key identity)
      (byte_buf.bytes-to-string target))
    ""))

;: Verify that a connected stream and origin-form target match a prepared exchange.
(define (connected-stream-matches-prepared?
  [stream : (& HttpConnectedStream)]
  [prepared : (& exchange.HttpPreparedExchange)]
  [target : (& bytes)]) : bool
  (let
    [destination : String (connected-stream-destination-key stream target)]
    (and
      (> (string.string-length destination) 0)
      (exchange.prepared-destination-matches? prepared (& destination)))))

;: Translate a resolver failure under the DNS budget into a secret-free transport error.
(define (dns-transport-error
  [error : resolver.ResolveError]
  [budget : (& query.QueryBudget)]
  [origin-key : String]) : HttpTransportError
  (match (& error)
    [(InvalidName _)
      (HttpTransportError
        (HttpPhaseDns)
        (DnsInvalidName)
        origin-key
        (HttpRetryNotSafe)
        (HttpDispositionNotOpened))]
    [(NotFound)
      (HttpTransportError
        (HttpPhaseDns)
        (DnsNotFound)
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]
    [(NoData)
      (HttpTransportError
        (HttpPhaseDns)
        (DnsNoData)
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]
    [(Canceled)
      (HttpTransportError
        (HttpPhaseDns)
        (Canceled)
        origin-key
        (HttpRetryNotSafe)
        (HttpDispositionNotOpened))]
    [(ClockUnavailable)
      (HttpTransportError
        (HttpPhaseDns)
        (ClockUnavailable)
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]
    [(Timeout)
      (HttpTransportError
        (HttpPhaseDns)
        (TimedOut)
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]
    [(LimitExceeded)
      (HttpTransportError
        (HttpPhaseDns)
        (if budget.exchange-denied?
          (WorkExhausted)
          (DnsFailed))
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]
    [(TransportUnavailable _)
      (HttpTransportError
        (HttpPhaseDns)
        (TransportUnavailable)
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]
    [(InvalidRequest)
      (HttpTransportError
        (HttpPhaseConfig)
        (InvalidConfig)
        origin-key
        (HttpRetryNotSafe)
        (HttpDispositionNotOpened))]
    [_
      (HttpTransportError
        (HttpPhaseDns)
        (DnsFailed)
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]))

;: Translate a clock/cancellation stop during DNS planning.
(define (dns-clock-error [error : query.QueryError] [origin-key : String]) : HttpTransportError
  (match error.kind
    [(Canceled)
      (HttpTransportError
        (HttpPhaseDns)
        (Canceled)
        origin-key
        (HttpRetryNotSafe)
        (HttpDispositionNotOpened))]
    [(DeadlineExpired)
      (HttpTransportError
        (HttpPhaseDns)
        (TimedOut)
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]
    [_
      (HttpTransportError
        (HttpPhaseDns)
        (ClockUnavailable)
        origin-key
        (HttpRetryBeforeRequestBytes)
        (HttpDispositionNotOpened))]))

;: Map the last destination socket error category into a bounded connect error kind.
(define (connect-socket-kind [last : (& connect.Category)]) : HttpTransportErrorKind
  (match last
    [(Failed kind)
      (match kind
        [(ConnectionRefused) (ConnectRefused)]
        [(NetworkUnreachable) (ConnectUnreachable)]
        [(TimedOut) (TimedOut)]
        [(or (Unavailable) (UnsupportedTarget) (UnsupportedAddressFamily)
             (UnsupportedCapability))
          (TransportUnavailable)]
        [_ (ConnectFailed)])]
    [(None) (ConnectFailed)]))

;: Translate a `connect.connect-addresses!` stop into a secret-free transport error.
(define (connect-transport-error
  [failure : connect.Failure]
  [attempts : (& connect.Attempts)]
  [origin-key : String]) : HttpTransportError
  (let
    [disposition : HttpTransportDisposition
      (if (> attempts.count 0)
        (HttpDispositionClosed)
        (HttpDispositionNotOpened))]
    (match (& failure)
      [(InvalidRequest)
        (HttpTransportError
          (HttpPhaseConfig)
          (InvalidConfig)
          origin-key
          (HttpRetryNotSafe)
          disposition)]
      [(Canceled)
        (HttpTransportError
          (HttpPhaseConnect)
          (Canceled)
          origin-key
          (HttpRetryNotSafe)
          disposition)]
      [(TimedOut)
        (HttpTransportError
          (HttpPhaseConnect)
          (TimedOut)
          origin-key
          (HttpRetryBeforeRequestBytes)
          disposition)]
      [(ClockUnavailable)
        (HttpTransportError
          (HttpPhaseConnect)
          (ClockUnavailable)
          origin-key
          (HttpRetryBeforeRequestBytes)
          disposition)]
      [(WorkExhausted)
        (HttpTransportError
          (HttpPhaseConnect)
          (WorkExhausted)
          origin-key
          (HttpRetryBeforeRequestBytes)
          disposition)]
      [(AddressCap)
        (HttpTransportError
          (HttpPhaseConnect)
          (AddressCapReached)
          origin-key
          (HttpRetryBeforeRequestBytes)
          disposition)]
      [(ConnectFailed)
        (HttpTransportError
          (HttpPhaseConnect)
          (connect-socket-kind (& attempts.last))
          origin-key
          (HttpRetryBeforeRequestBytes)
          disposition)]
      [(Dns _)
        (HttpTransportError
          (HttpPhaseDns)
          (DnsFailed)
          origin-key
          (HttpRetryBeforeRequestBytes)
          disposition)])))

;: Roll back a newly connected TCP stream when post-connect checks stop publication.
(define (rollback-connected
  [stream : net.TcpStream]
  [kind : HttpTransportErrorKind]
  [retry-safety : HttpTransportRetrySafety]
  [origin-key : String]) : HttpConnectResult
  (net.cleanup-tcp-stream stream)
  (HttpConnectErr
    (HttpTransportError
      (HttpPhaseConnect)
      kind
      origin-key
      retry-safety
      (HttpDispositionClosed))))

;: Result of preparing a detached resolver plan for an `HttpOrigin` host.
(defenum OriginPlanResult
  (:must-use)
  (OriginPlanReady resolver.PreparedPlan)
  (OriginPlanErr HttpTransportError))

;: Prepare a detached resolver plan for an `HttpOrigin` host, handling IPv4/IPv6
;: literals directly and parsing host names in a temporary scratch arena.
(define (prepare-origin-plan
  [state : (& resolver.Resolver)]
  [host : (& url.UrlHost)]
  [family : policy.FamilyPolicy]
  [budget : (&mut query.QueryBudget)]
  [origin-key : String]) : OriginPlanResult
  (with
    ([scratch (arena.make) arena.destroy-safe!])
    (let
      [parsed : policy.Host
        (match host
          [(UrlHostIpv4 addr) (policy.Literal (ip.V4 addr))]
          [(UrlHostIpv6 addr) (policy.Literal (ip.V6 addr))]
          [(UrlHostName name) (in-arena scratch (policy.parse-host name))])]
      (match (& parsed)
        [(BadName _)
          (return
            (OriginPlanErr
              (HttpTransportError
                (HttpPhaseDns)
                (DnsInvalidName)
                origin-key
                (HttpRetryNotSafe)
                (HttpDispositionNotOpened))))]
        [_ unit])
      (match (query.clock-check budget budget.deadline)
        [(Stopped error)
          (return (OriginPlanErr (dns-clock-error error origin-key)))]
        [_ unit])
      (OriginPlanReady
        (with-escape
          scratch
          (resolver.prepare-host-plan state (& parsed) family))))))

;: How a connected TCP stream becomes an exchange transport: plain, or a
;: verified TLS session over a configuration the caller keeps alive.
(defenum SecurityPlan
  (:lifetimes c)
  (SecurityPlain)
  (SecurityTls (& c tls.TlsConfig) i64))

;: Whether an `HttpTlsSession` has loaded the configuration of its mode.
(defenum HttpTlsSessionConfig
  (HttpTlsSessionUnloaded)
  (HttpTlsSessionLoaded tls.TlsConfig))

;: The TLS state of one `HttpTlsMode`: the mode and, after the first verified
;: `https` dial, the configuration built from that same mode in `home`, the
;: arena the session was made in. Only `tls-session` builds one, so the trust
;: identity a stream carries always names the configuration that verified it,
;: and every dial through the session reads the trust store at most once.
(defstruct HttpTlsSession
  (home arena.Arena (:opaque))
  (mode HttpTlsMode (:opaque))
  (config HttpTlsSessionConfig (:opaque)))

;: A TLS session for `mode` in the current arena; it loads nothing yet.
(define (tls-session [mode : HttpTlsMode]) : HttpTlsSession
  (HttpTlsSession (arena.current) mode (HttpTlsSessionUnloaded)))

;: The TLS mode of `session`.
(define (tls-session-mode [session : (& s HttpTlsSession)]) : (& s HttpTlsMode)
  (& session.mode))

;: The transport policy of an origin, decided without touching any trust store.
(defenum SecurityCheck
  (:must-use)
  (SecurityCheckPlain)
  (SecurityCheckTls i64)
  (SecurityCheckRejected HttpTransportError))

;: Check the scheme against `mode` before network work: plain for `http`,
;: the handshake deadline for verified `https`, and `UnsupportedTransport`
;: for `https` without TLS.
(define (security-check [origin : (& url.HttpOrigin)] [mode : (& HttpTlsMode)]) : SecurityCheck
  (match (& origin.scheme)
    [(HttpSchemeHttp) (SecurityCheckPlain)]
    [(HttpSchemeHttps)
      (match mode
        [(HttpTlsOff)
          (SecurityCheckRejected
            (HttpTransportError
              (HttpPhasePolicy)
              (UnsupportedTransport)
              (url.http-origin-key origin)
              (HttpRetryNotSafe)
              (HttpDispositionNotOpened)))]
        [(HttpTlsVerified profile) (SecurityCheckTls profile.handshake-ms)])]))

;: The error for a trust source that cannot be loaded, before any socket.
(define (trust-unavailable [origin : (& url.HttpOrigin)]) : HttpTransportError
  (HttpTransportError
    (HttpPhaseConfig)
    (TlsTrustUnavailable)
    (url.http-origin-key origin)
    (HttpRetryNotSafe)
    (HttpDispositionNotOpened)))

;: Build the connection configuration of `mode`: `ConfigErr` for
;: `HttpTlsOff`, else `tls-profile-config` of its profile.
(define (tls-mode-config [mode : (& HttpTlsMode)]) : tls.TlsConfigResult
  (match mode
    [(HttpTlsOff) (tls.ConfigErr (tls.NoTrustAnchors))]
    [(HttpTlsVerified profile) (tls-profile-config profile)]))

;: Map a TLS handshake failure to a secret-free transport error kind.
(define (tls-handshake-kind [error : (& tls.TlsError)]) : HttpTransportErrorKind
  (match error
    [(CertificateRejected rejection)
      (match rejection
        [(UntrustedChain) (TlsUntrusted)]
        [(or (UnsupportedAlgorithm) (UnsupportedKey))
          (TlsUnsupportedCertificate)]
        [(IdentityMismatch) (TlsIdentityMismatch)]
        [_ (TlsCertificateInvalid)])]
    [(InvalidServerName _) (InvalidConfig)]
    [(TransportFailure (WorkExhausted)) (WorkExhausted)]
    [(TimedOut) (TimedOut)]
    [(Canceled) (Canceled)]
    [(ClockUnavailable) (ClockUnavailable)]
    [_ (TlsHandshakeFailed)]))

;: A ready exchange adapter, or the error after its socket was closed.
(defenum SecureResult
  (:must-use)
  (:cleanup drop-secure-result)
  (SecureReady exchange.HttpExchangeAdapter (:owned))
  (SecureFailed HttpTransportError))

;: Wrap a connected TCP stream as plain HTTP, or complete the verified TLS
;: handshake under the TLS-handshake deadline. The canonical origin host is
;: both the SNI and the reference identity. Request phase limits start when
;: the transport is ready.
(define (secure-stream
  [security : (& (SecurityPlan c))]
  [origin : (& url.HttpOrigin)]
  [stream : net.TcpStream]
  [config : (& HttpConnectorConfig)]
  [connected-ms : i64]
  [overall-deadline : net.NetDeadline]
  [cap : query.Capabilities]) : SecureResult
  (match security
    [(SecurityTls tls-config handshake-ms)
      (let
        [origin-key : String (url.http-origin-key origin)]
        [limits : net.NetLimits
          (net.NetLimits
            (net.Deadline
              (phase-deadline-at connected-ms handshake-ms overall-deadline))
            cap.canceled
            config.io-work)]
        (match (tls.connect
          tls-config
          (& (origin-server-name (& origin.host)))
          stream
          limits)
          [(ConnectFailed error)
            (let
              [kind : HttpTransportErrorKind (tls-handshake-kind (& error))]
              (SecureFailed
                (HttpTransportError
                  (HttpPhaseTlsHandshake)
                  kind
                  origin-key
                  (match kind
                    [(Canceled) (HttpRetryNotSafe)]
                    [_ (HttpRetryBeforeRequestBytes)])
                  (HttpDispositionClosed))))]
          [(Connected secured)
            (let
              [ready-ms : i64 (cap.transport.now-ms cap.transport.context)]
              (if (< ready-ms connected-ms)
                (begin
                  (tls.abort secured)
                  (SecureFailed
                    (HttpTransportError
                      (HttpPhaseTlsHandshake)
                      (ClockUnavailable)
                      origin-key
                      (HttpRetryBeforeRequestBytes)
                      (HttpDispositionClosed))))
                (SecureReady
                  (exchange.exchange-tls-adapter
                    secured
                    (request-write-limits
                      (& config.deadlines)
                      ready-ms
                      overall-deadline
                      cap.canceled
                      config.io-work)))))]))]
    [_
      (SecureReady
        (exchange.exchange-tcp-adapter
          stream
          (request-write-limits
            (& config.deadlines)
            connected-ms
            overall-deadline
            cap.canceled
            config.io-work)))]))

;: Resolve and connect to a canonical HTTP origin under distinct DNS and
;: connect deadlines without TLS: `https` fails closed with
;: `UnsupportedTransport` and no network I/O.
(define (connect-origin!
  [state : (&mut resolver.Resolver)]
  [origin : (& url.HttpOrigin)]
  [config : HttpConnectorConfig]
  [cap : query.Capabilities]) : HttpConnectResult
  (let
    [session : HttpTlsSession (tls-session (HttpTlsOff))]
    (connect-origin-tls! state origin config (&mut session) cap)))

;: Resolve and connect to a canonical HTTP origin under distinct DNS and
;: connect deadlines. Under `HttpTlsVerified`, an `https` origin then
;: completes a verified TLS handshake under the profile's handshake deadline.
;: The first such dial loads the session's configuration, unless canceled
;: first; an unreadable trust source is `TlsTrustUnavailable` before any
;: socket, and the next dial tries again.
(define (connect-origin-tls!
  [state : (&mut resolver.Resolver)]
  [origin : (& url.HttpOrigin)]
  [config : HttpConnectorConfig]
  [session : (&mut HttpTlsSession)]
  [cap : query.Capabilities]) : HttpConnectResult
  (let
    [origin-key : String (url.http-origin-key origin)]
    (when
      (or
        (not (connector-config-valid? (& config)))
        (not (tls-mode-valid? (& session.mode)))
        (< origin.port 1)
        (> origin.port 65535))
      (return
        (HttpConnectErr
          (HttpTransportError
            (HttpPhaseConfig)
            (InvalidConfig)
            origin-key
            (HttpRetryNotSafe)
            (HttpDispositionNotOpened)))))
    (match (security-check origin (& session.mode))
      [(SecurityCheckRejected error) (HttpConnectErr error)]
      [(SecurityCheckPlain)
        (connect-planned!
          state
          origin
          config
          (& session.mode)
          (& (SecurityPlain))
          cap)]
      [(SecurityCheckTls handshake-ms)
        (begin
          (match (& session.config)
            [(HttpTlsSessionUnloaded)
              ;; A canceled dial fails as `connect-planned!` would, without loading.
              (if (cap.canceled)
                (return
                  (HttpConnectErr
                    (HttpTransportError
                      (HttpPhaseDns)
                      (Canceled)
                      origin-key
                      (HttpRetryNotSafe)
                      (HttpDispositionNotOpened))))
                (match (in-arena
                  session.home
                  (tls-mode-config (& session.mode)))
                  [(ConfigErr _)
                    (return (HttpConnectErr (trust-unavailable origin)))]
                  [(ConfigOk loaded)
                    (set! session.config (HttpTlsSessionLoaded loaded))]))]
            [_ unit])
          (match (& session.config)
            [(HttpTlsSessionLoaded tls-config)
              (connect-planned!
                state
                origin
                config
                (& session.mode)
                (& (SecurityTls tls-config handshake-ms))
                cap)]
            [(HttpTlsSessionUnloaded)
              (HttpConnectErr (trust-unavailable origin))]))])))

;: Resolve, connect and, for `https`, verify the TLS peer. `security` was
;: checked before any network work.
(define (connect-planned!
  [state : (&mut resolver.Resolver)]
  [origin : (& url.HttpOrigin)]
  [config : HttpConnectorConfig]
  [mode : (& HttpTlsMode)]
  [security : (& (SecurityPlan c))]
  [cap : query.Capabilities]) : HttpConnectResult
  (let
    [origin-key : String (url.http-origin-key origin)]
    (when
      (cap.canceled)
      (return
        (HttpConnectErr
          (HttpTransportError
            (HttpPhaseDns)
            (Canceled)
            origin-key
            (HttpRetryNotSafe)
            (HttpDispositionNotOpened)))))
    (let
      [started-ms : i64 (cap.transport.now-ms cap.transport.context)]
      (when
        (< started-ms 0)
        (return
          (HttpConnectErr
            (HttpTransportError
              (HttpPhaseDns)
              (ClockUnavailable)
              origin-key
              (HttpRetryBeforeRequestBytes)
              (HttpDispositionNotOpened)))))
      (let
        [overall-deadline : net.NetDeadline
          (resolve-overall-deadline (& config.deadlines) started-ms)]
        (when
          (deadline-expired? started-ms overall-deadline)
          (return
            (HttpConnectErr
              (HttpTransportError
                (HttpPhaseDns)
                (TimedOut)
                origin-key
                (HttpRetryBeforeRequestBytes)
                (HttpDispositionNotOpened)))))
        (let
          [dns-deadline : i64
            (phase-deadline-at
              started-ms
              config.deadlines.dns-ms
              overall-deadline)]
          [dns-budget : query.QueryBudget
            (query.new-budget
              (query.connected-runtime cap)
              dns-deadline
              config.dns-work)]
          (set! dns-budget.last-now started-ms)
          (let
            [plan : resolver.PreparedPlan
              (match (prepare-origin-plan
                state
                (& origin.host)
                config.family
                (&mut dns-budget)
                (string.copy origin-key))
                [(OriginPlanReady prepared) prepared]
                [(OriginPlanErr error) (return (HttpConnectErr error))])]
            [addresses : policy.Addresses
              (match (resolver.finish-plan! state plan (&mut dns-budget))
                [(Resolved answers) answers]
                [(ResolveFailed error)
                  (return
                    (HttpConnectErr
                      (dns-transport-error error (& dns-budget) origin-key)))])]
            (when
              (cap.canceled)
              (return
                (HttpConnectErr
                  (HttpTransportError
                    (HttpPhaseConnect)
                    (Canceled)
                    origin-key
                    (HttpRetryNotSafe)
                    (HttpDispositionNotOpened)))))
            (let
              [dns-completed-ms : i64
                (cap.transport.now-ms cap.transport.context)]
              (when
                (or
                  (< dns-completed-ms 0)
                  (< dns-completed-ms dns-budget.last-now))
                (return
                  (HttpConnectErr
                    (HttpTransportError
                      (HttpPhaseConnect)
                      (ClockUnavailable)
                      origin-key
                      (HttpRetryBeforeRequestBytes)
                      (HttpDispositionNotOpened)))))
              (when
                (deadline-expired? dns-completed-ms overall-deadline)
                (return
                  (HttpConnectErr
                    (HttpTransportError
                      (HttpPhaseConnect)
                      (TimedOut)
                      origin-key
                      (HttpRetryBeforeRequestBytes)
                      (HttpDispositionNotOpened)))))
              (let
                [connect-deadline : i64
                  (phase-deadline-at
                    dns-completed-ms
                    config.deadlines.connect-ms
                    overall-deadline)]
                [connect-budget : query.QueryBudget
                  (query.new-budget
                    (query.connected-runtime cap)
                    connect-deadline
                    config.connect-work)]
                (when
                  (>= dns-completed-ms connect-deadline)
                  (return
                    (HttpConnectErr
                      (HttpTransportError
                        (HttpPhaseConnect)
                        (TimedOut)
                        origin-key
                        (HttpRetryBeforeRequestBytes)
                        (HttpDispositionNotOpened)))))
                (set! connect-budget.last-now dns-completed-ms)
                (match (connect.connect-addresses!
                  (& addresses)
                  (cast origin.port : u16)
                  config.address-cap
                  cap
                  (&mut connect-budget))
                  [(Stopped failure attempts)
                    (HttpConnectErr
                      (connect-transport-error failure (& attempts) origin-key))]
                  [(Connected stream peer)
                    (when
                      (cap.canceled)
                      (return
                        (rollback-connected
                          stream
                          (Canceled)
                          (HttpRetryNotSafe)
                          origin-key)))
                    (let
                      [connected-ms : i64
                        (cap.transport.now-ms cap.transport.context)]
                      (when
                        (or
                          (< connected-ms 0)
                          (< connected-ms connect-budget.last-now))
                        (return
                          (rollback-connected
                            stream
                            (ClockUnavailable)
                            (HttpRetryBeforeRequestBytes)
                            origin-key)))
                      (when
                        (>= connected-ms connect-deadline)
                        (return
                          (rollback-connected
                            stream
                            (TimedOut)
                            (HttpRetryBeforeRequestBytes)
                            origin-key)))
                      (let
                        [adapter : exchange.HttpExchangeAdapter
                          (match (secure-stream
                            security
                            origin
                            stream
                            (& config)
                            connected-ms
                            overall-deadline
                            cap)
                            [(SecureReady adapter) adapter]
                            [(SecureFailed error)
                              (return (HttpConnectErr error))])]
                        [identity : HttpTransportIdentity
                          (transport-identity origin mode)]
                        [timestamps : HttpConnectTimestamps
                          (HttpConnectTimestamps
                            started-ms
                            dns-completed-ms
                            connected-ms
                            overall-deadline)]
                        (HttpConnectOk
                          (HttpConnectedStream
                            (exchange.exchange-open adapter)
                            peer
                            (copy-origin origin)
                            identity
                            timestamps))))])))))))))

;: Resolve and connect to the canonical origin of a parsed `HttpUrl`.
(define (connect-url!
  [state : (&mut resolver.Resolver)]
  [destination : (& url.HttpUrl)]
  [config : HttpConnectorConfig]
  [cap : query.Capabilities]) : HttpConnectResult
  (let
    [origin : url.HttpOrigin (url.http-url-origin destination)]
    (connect-origin! state (& origin) config cap)))

;: Verify an approved #7183 `HttpRedirectExchange` plan and connect to its origin.
;: Tampered or mismatched plans fail closed with `UnapprovedTarget` before I/O.
(define (connect-redirect-plan!
  [state : (&mut resolver.Resolver)]
  [plan : (& redirect.HttpRedirectExchange)]
  [config : HttpConnectorConfig]
  [cap : query.Capabilities]) : HttpConnectResult
  (unless
    (redirect-plan-origin-valid? plan)
    (let
      [origin : url.HttpOrigin (url.http-url-origin (& plan.request.url))]
      (return
        (HttpConnectErr
          (HttpTransportError
            (HttpPhasePolicy)
            (UnapprovedTarget)
            (url.http-origin-key (& origin))
            (HttpRetryNotSafe)
            (HttpDispositionNotOpened))))))
  (connect-origin! state (& plan.origin) config cap))

;: Verify a #7339 origin-auth `(origin, target)` pair and connect to its origin.
;: Malformed or non-origin-form targets fail closed with `UnapprovedTarget` before I/O.
(define (connect-auth-target!
  [state : (&mut resolver.Resolver)]
  [origin : (& url.HttpOrigin)]
  [target : (& bytes)]
  [config : HttpConnectorConfig]
  [cap : query.Capabilities]) : HttpConnectResult
  (unless
    (origin-form-target-valid? target)
    (return
      (HttpConnectErr
        (HttpTransportError
          (HttpPhasePolicy)
          (UnapprovedTarget)
          (url.http-origin-key origin)
          (HttpRetryNotSafe)
          (HttpDispositionNotOpened)))))
  (connect-origin! state origin config cap))