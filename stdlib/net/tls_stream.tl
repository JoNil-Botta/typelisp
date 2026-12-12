;# Default-verifying TLS 1.3 client stream over an owned TCP connection.
;#
;# Build a `TlsConfig` from explicit PEM anchors (`config-from-pem`), an
;# anchor set (`config-with-anchors`) or a store load such as
;# `(config-from-store (x509_trust_system.system-anchors))`. A trust-store
;# failure is a `TrustStoreFailed` config error, never an empty set.
;# Certificate path, validity window, key usage and the server name are always
;# verified; there is no switch to disable verification and only TLS 1.3 is
;# offered. Revocation is not checked.
;#
;# `connect` adopts a connected `net.TcpStream`, derives the DNS or IP
;# reference identity from the server name (a DNS name is also sent as SNI)
;# and drives the handshake under the caller's `net.NetLimits`. The deadline
;# and cancellation probe cover the whole operation, and `work` bounds the
;# transport attempts of one `connect`, `read`, `write` or `close` together:
;# each attempt is charged one unit and receives only the units left. A silent
;# peer fails with `TimedOut` at the deadline; a peer that keeps sending
;# records or bytes without finishing the handshake fails with
;# `TransportFailure WorkExhausted` once the budget is spent, and `close` is
;# bounded the same way. Each `read`/`write` moves the stream in and returns
;# it with one `TlsIo` outcome, like `http_exchange`'s transport contract: for
;# a nonempty view `TlsProgress` is positive and at most the view (an empty
;# view returns `TlsProgress 0` without I/O), `TlsWouldBlock` transfers
;# nothing (would-block, interruption or exhausted work budget), `TlsEnd` is
;# the peer's authenticated close_notify, and `TlsFailed` is terminal.
;#
;# Every failure is fail-closed: secrets are wiped, a staged fatal alert gets
;# one nonblocking send attempt and the socket is closed exactly once. Later
;# operations return the same error. EOF without close_notify is `Truncated`,
;# distinct from `TlsEnd`. `close` sends close_notify, drains it and shuts
;# down the write half; dropping a stream aborts it without an alert.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.tls_client as tls)
(import stdlib.net.tls_client_hello as hello)
(import stdlib.net.tls_client_verify as verify)
(import stdlib.net.tls_transcript as transcript)
(import stdlib.net.tls_wire as wire)
(import stdlib.string)
(import stdlib.time)
(import stdlib.tls_record as record)
(import stdlib.x509)
(import stdlib.x509_path as path)
(import stdlib.x509_trust as trust)

;: The certificate validity instant: the system clock or a fixed Unix time.
(defenum ValidationTime
  (SystemTime)
  (FixedTime i64))

;: Trust anchors, an optional ALPN protocol and bounded parser budgets.
(defstruct TlsConfig
  (anchors trust.Anchors (:opaque))
  (alpn buf.ByteBuf (:opaque))
  (time ValidationTime (:opaque)))

;: Configuration failures. A store that exists but cannot be read stays an error.
(defenum TlsConfigError
  (TrustStoreFailed trust.LoadError)
  (NoTrustAnchors)
  (InvalidAlpn))

;: A usable configuration or the reason none was built.
(defenum TlsConfigResult
  (:must-use)
  (ConfigOk TlsConfig)
  (ConfigErr TlsConfigError))

;: Typed, secret-free failure. Alert payloads are TLS alert descriptions.
;: `CertificateRejected` carries the verifier's reason (untrusted chain,
;: identity mismatch, path category such as validity) whatever alert was sent.
;: `VersionRefused` is a protocol_version alert from either side.
(defenum TlsError
  (InvalidServerName x509.ServiceIdentityErrorKind)
  (InvalidConfiguration)
  (RandomUnavailable)
  (ClockUnavailable)
  (CertificateRejected verify.Rejection)
  (VersionRefused)
  (ProtocolFailure i64)
  (PeerFailure i64)
  (Truncated)
  (TimedOut)
  (Canceled)
  (TransportFailure net.NetErrorKind)
  (InternalFailure))

;: Sticky stream health; a failed stream has already closed its socket.
(defenum Health
  (Healthy)
  (Failed TlsError))

;: Outcome of the most recent single transport attempt; Blocked keeps the
;: would-block, interruption or work-exhaustion kind.
(defenum Pump
  (Advanced)
  (Blocked net.NetErrorKind))

;: Wipe buffered plaintext on every exit.
(define (wipe [plain : buf.ByteBuf]) : unit
  (record.clear-plaintext! (&mut plain)))

;: An authenticated TLS session and the TCP stream it owns. Dropping it aborts.
(defstruct TlsStream
  (:cleanup abort)
  (client tls.Client (:owned) (:opaque))
  (tcp net.TcpStream (:owned) (:opaque))
  (input buf.ByteBuf (:opaque))
  (start i64 (:opaque))
  (end i64 (:opaque))
  (plain buf.ByteBuf (:cleanup wipe) (:opaque))
  (taken i64 (:opaque))
  (health Health (:opaque))
  (pump Pump (:opaque)))

;: The authenticated stream, or the handshake failure after the socket closed.
(defenum TlsConnect
  (:must-use)
  (:cleanup close-connect)
  (Connected TlsStream (:owned))
  (ConnectFailed TlsError))

;: One transfer outcome. Progress is at most the offered view and positive
;: unless the view is empty.
(defenum TlsIo
  (:must-use)
  (TlsProgress i64)
  (TlsWouldBlock)
  (TlsEnd)
  (TlsFailed TlsError))

;: The stream moved back with the outcome of one read or write.
(defstruct TlsStreamIo
  (:cleanup close-io)
  (io TlsIo)
  (stream TlsStream (:owned)))

;: Graceful close outcome. The socket is closed either way.
(defenum TlsClose
  (:must-use)
  (TlsClosed)
  (TlsCloseFailed TlsError))

;: A configuration with the default parser budgets.
(define (configure [anchors : trust.Anchors]) : TlsConfigResult
  (if (= (trust.count (& anchors)) 0)
    (ConfigErr (NoTrustAnchors))
    (ConfigOk (TlsConfig anchors (buf.new) (SystemTime)))))

;: Certificate, path search and identity budgets used by every connection.
(define (default-policy) : verify.Policy
  (verify.Policy
    (x509.default-limits)
    (path.default-limits)
    (x509.service-identity-default-limits)))

;: Trust exactly `anchors`; an empty set is rejected.
(define (config-with-anchors [anchors : trust.Anchors]) : TlsConfigResult
  (configure anchors))

;: Trust the certificates of one PEM bundle, labelled for diagnostics.
(define (config-from-pem [label : (& str)] [pem : (& bytes)]) : TlsConfigResult
  (let
    [limits (trust.default-limits)]
    (config-from-store
      (trust.load-pem (trust.empty) (string.copy label) pem limits))))

;: Trust the result of a store load, such as
;: `x509_trust_system.system-anchors`. A load error stays `TrustStoreFailed`.
(define (config-from-store [loaded : trust.Result]) : TlsConfigResult
  (match loaded
    [(trust.AnchorsErr error) (ConfigErr (TrustStoreFailed error))]
    [(trust.AnchorsOk anchors) (configure anchors)]))

;: Offer exactly one ALPN protocol name of 1 to 255 bytes.
(define (config-with-alpn [config : TlsConfig] [protocol : (& bytes)]) : TlsConfigResult
  (let
    [n (buf.bytes-length protocol)]
    (if (or (< n 1) (> n 255))
      (ConfigErr (InvalidAlpn))
      (begin
        (set! config.alpn (buf.from-bytes protocol))
        (ConfigOk config)))))

;: Validate certificates at a fixed Unix time in milliseconds instead of now.
(define (config-with-validation-time [config : TlsConfig] [unix-ms : i64]) : TlsConfig
  (set! config.time (FixedTime unix-ms))
  config)

;: Map a reactor termination to a typed error; Live means no failure.
;: A verifier rejection takes precedence over the alert it caused.
(define (end-error [c : (& tls.Client)]) : TlsError
  (match (tls.certificate-rejection c)
    [(verify.NoRejection) unit]
    [(verify.MalformedChain)
      (return (CertificateRejected (verify.MalformedChain)))]
    [(verify.UntrustedChain)
      (return (CertificateRejected (verify.UntrustedChain)))]
    [(verify.PathRejected category)
      (return (CertificateRejected (verify.PathRejected category)))]
    [(verify.UnsupportedAlgorithm)
      (return (CertificateRejected (verify.UnsupportedAlgorithm)))]
    [(verify.IdentityMismatch)
      (return (CertificateRejected (verify.IdentityMismatch)))]
    [(verify.UnsupportedKey)
      (return (CertificateRejected (verify.UnsupportedKey)))]
    [(verify.InvalidPolicy)
      (return (CertificateRejected (verify.InvalidPolicy)))])
  (match (tls.termination c)
    [(tls.LocalAlert code)
      (if (= code wire.alert-protocol-version)
        (VersionRefused)
        (ProtocolFailure code))]
    [(tls.PeerAlert code)
      (if (= code wire.alert-protocol-version)
        (VersionRefused)
        (PeerFailure code))]
    [(tls.Truncated) (Truncated)]
    [(tls.Canceled) (Canceled)]
    [(tls.TimedOut) (TimedOut)]
    [_ (InternalFailure)]))

;: True after the stream failed and closed its socket.
(define (failed? [s : (& TlsStream)]) : bool
  (match s.health
    [(Failed _) true]
    [(Healthy) false]))

;: The sticky failure, or InternalFailure for a healthy stream.
(define (failure [s : (& TlsStream)]) : TlsError
  (match s.health
    [(Failed error) error]
    [(Healthy) (InternalFailure)]))

;: Fail closed once: retire the session, offer a staged alert to the transport
;: without waiting, wipe buffered plaintext and close the socket.
(define (fail [s : TlsStream] [error : TlsError]) : TlsStream
  (when (failed? (& s)) (return s))
  (match (tls.termination (& s.client))
    [(tls.Live) (set! s.client (tls.transport-status s.client (tls.Cancel)))]
    [_ unit])
  (let
    [n (buf.bytes-length (tls.pending (& s.client)))]
    (when
      (> n 0)
      (let
        [_
          (net.tcp-stream-try-write!
            (&mut s.tcp)
            (tls.pending (& s.client))
            0
            n)]
        unit)))
  (let
    [_ (net.tcp-stream-close! (&mut s.tcp))]
    unit)
  (record.clear-plaintext! (&mut s.plain))
  (set! s.taken 0)
  (set! s.start 0)
  (set! s.end 0)
  (set! s.health (Failed error))
  s)

;: Fail closed if the reactor terminated.
(define (settle [s : TlsStream]) : TlsStream
  (match (tls.termination (& s.client))
    [(tls.Live) s]
    [_
      (let
        [error (end-error (& s.client))]
        (fail s error))]))

;: Translate a socket error. Would-block style results keep every cursor.
(define (transport-error [s : TlsStream] [kind : net.NetErrorKind]) : TlsStream
  (match kind
    [(or (net.WouldBlock) (net.Interrupted) (net.WorkExhausted))
      (set! s.pump (Blocked kind))
      s]
    [(net.TimedOut)
      (set! s.client (tls.transport-status s.client (tls.Timeout)))
      (fail s (TimedOut))]
    [(net.Canceled)
      (set! s.client (tls.transport-status s.client (tls.Cancel)))
      (fail s (Canceled))]
    [_
      (set! s.client (tls.transport-status s.client (tls.TransportError)))
      (fail s (TransportFailure kind))]))

;: Send pending ciphertext once, or read and feed at most one record.
(define (pump [s : TlsStream] [limits : net.NetLimits]) : TlsStream
  (set! s.pump (Advanced))
  (let
    [n (buf.bytes-length (tls.pending (& s.client)))]
    (when
      (> n 0)
      (let
        [r
          (net.tcp-stream-write!
            (&mut s.tcp)
            (tls.pending (& s.client))
            0
            n
            limits)]
        (return
          (match r.status
            [(net.Err error) (transport-error s error.kind)]
            [(net.Ok)
              (if (and (> r.count 0) (<= r.count n))
                (begin
                  (set! s.client (tls.acknowledge s.client r.count))
                  (settle s))
                (fail s (TransportFailure (net.ZeroProgress))))])))))
  (when
    (= s.start s.end)
    (let
      [capacity (buf.len (& s.input))]
      [r
        (net.tcp-stream-read!
          (&mut s.tcp)
          (buf.as-mut-bytes (&mut s.input))
          0
          capacity
          limits)]
      (match r.status
        [(net.Err error) (return (transport-error s error.kind))]
        [(net.Ok)
          (when
            r.eof?
            (set! s.client (tls.transport-status s.client (tls.EndOfStream)))
            (return (settle s)))
          (set! s.start 0)
          (set! s.end r.count)])))
  (set!
    s.client
    (tls.feed
      s.client
      (buf.bytes-slice-view
        (buf.as-bytes (& s.input))
        s.start
        (- s.end s.start))))
  (let
    [taken (tls.consumed-input (& s.client))]
    (set! s.start (+ s.start taken))
    (set! s (settle s))
    ;; A healthy reactor that neither consumed input nor exposed work cannot advance.
    (when
      (and
        (= taken 0)
        (not (failed? (& s)))
        (match (tls.poll (& s.client))
          [(tls.NeedInput) true]
          [_ false]))
      (return (fail s (InternalFailure))))
    s))

;: A started client session or the reason it could not start.
(defenum Session
  (:must-use)
  (:cleanup close-session)
  (SessionReady tls.Client (:owned))
  (SessionFailed TlsError))

;: Derive the reference identity and SNI from `server-name`, then queue a
;: fresh ClientHello. IP literals are verified but never sent as SNI.
(define (start-session [config : (& TlsConfig)] [server-name : (& str)]) : Session
  (let
    [references (x509.service-references-new)]
    [sni : String ""]
    (match (x509.service-reference server-name)
      [(x509.ServiceReferenceErr error)
        (return (SessionFailed (InvalidServerName error.kind)))]
      [(x509.ServiceReferenceOk reference)
        (match reference
          [(x509.Dns _)
            (let
              [n (string-length server-name)]
              (set!
                sni
                (if (= (string-ref server-name (- n 1)) '.')
                  (string.substring server-name 0 (- n 1))
                  (string.copy server-name))))]
          [(x509.Ip _) unit])
        (match (x509.service-reference-add!
          (&mut references)
          reference
          (x509.service-identity-default-limits))
          [(x509.ServiceReferenceAddErr error)
            (return (SessionFailed (InvalidServerName error.kind)))]
          [(x509.ServiceReferenceAdded) unit])])
    (let
      [now
        (match config.time
          [(FixedTime value) value]
          [(SystemTime)
            (match (time.unix-ms)
              [(time.OkTimeMs value) value]
              [(time.ErrTimeMs _) (return (SessionFailed (ClockUnavailable)))])])]
      [anchors
        (match (trust.union
          (trust.empty)
          (& config.anchors)
          (trust.default-limits))
          [(trust.AnchorsOk value) value]
          [(trust.AnchorsErr _) (return (SessionFailed (InvalidConfiguration)))])]
      [auth
        (tls.Authentication
          anchors
          references
          (default-policy)
          now
          verify.verify)]
      (match (tls.start
        (hello.Offer sni (buf.from-bytes (buf.as-bytes (& config.alpn))))
        auth
        (tls.system-randomness)
        (wire.default-limits)
        (transcript.default-limits))
        [(tls.InvalidConfiguration) (SessionFailed (InvalidConfiguration))]
        [(tls.RandomFailed) (SessionFailed (RandomUnavailable))]
        [(tls.StartFailed) (SessionFailed (InternalFailure))]
        [(tls.Started client) (SessionReady client)]))))

;: The caller's deadline and cancellation with the `left` work units of the
;: operation not yet charged. Transport results do not report the work they
;: used, so every attempt is charged one unit by its operation.
(define (slice [limits : net.NetLimits] [left : i64]) : net.NetLimits
  (net.NetLimits limits.deadline limits.canceled left))

;: Charge one transport attempt to a connect or close: with no work left the
;: operation fails closed as `TransportFailure WorkExhausted`.
(define (bounded-pump [s : TlsStream] [limits : net.NetLimits] [left : i64]) : TlsStream
  (if (> left 0)
    (bounded (pump s (slice limits left)))
    (begin
      (set! s.pump (Blocked (net.WorkExhausted)))
      (bounded s))))

;: Inside connect and close, only interruption is retried; would-block and an
;: exhausted work budget end the operation so the caller's bound holds.
(define (bounded [s : TlsStream]) : TlsStream
  (match s.pump
    [(Advanced) s]
    [(Blocked (net.Interrupted)) s]
    [(Blocked kind)
      (set! s.client (tls.transport-status s.client (tls.TransportError)))
      (fail s (TransportFailure kind))]))

;: Drive the handshake until authenticated and the client Finished is sent.
;: Every transport attempt is charged to the one `limits.work` budget.
(define (handshake [s : TlsStream] [limits : net.NetLimits]) : TlsConnect
  (let
    [left limits.work]
    (while true
      (when
        (failed? (& s))
        (let
          [error (failure (& s))]
          (abort s)
          (return (ConnectFailed error))))
      (when
        (and
          (tls.authenticated? (& s.client))
          (= (buf.bytes-length (tls.pending (& s.client))) 0))
        (return (Connected s)))
      (set! s (bounded-pump s limits left))
      (set! left (- left 1)))
    (abort s)
    (ConnectFailed (InternalFailure))))

;: Handshake on an owned connected TCP stream under `limits`. Any failure
;: closes the socket and reports a typed error.
(define (connect
  [config : (& TlsConfig)]
  [server-name : (& str)]
  [tcp : net.TcpStream]
  [limits : net.NetLimits]) : TlsConnect
  (match (start-session config server-name)
    [(SessionFailed error)
      (net.cleanup-tcp-stream tcp)
      (ConnectFailed error)]
    [(SessionReady client)
      (let
        [limits-wire (wire.default-limits)]
        (handshake
          (TlsStream
            client
            tcp
            (buf.from-array
              (__tl_make-array u8 (+ 5 limits-wire.max-ciphertext-fragment)))
            0
            0
            (buf.with-capacity limits-wire.max-plaintext-fragment)
            0
            (Healthy)
            (Advanced))
          limits))]))

;: The ALPN protocol selected by the server, or an empty view.
(define (negotiated-alpn [s : (& s TlsStream)]) : (& s bytes)
  (tls.negotiated-alpn (& s.client)))

;: True while encrypted output awaits the transport.
(define (pending-output? [s : (& TlsStream)]) : bool
  (> (buf.bytes-length (tls.pending (& s.client))) 0))

;: Copy buffered plaintext into `out` and return the count.
(define (take-plain! [s : (&mut TlsStream)] [out : (&mut bytes)]) : i64
  (let
    [available (- (buf.len (& s.plain)) s.taken)]
    [n (buf.bytes-mut-length out)]
    (when (> n available) (set! n available))
    (for [i (iterator.range 0 n)]
      (buf.bytes-set!
        out
        i
        (buf.bytes-ref (buf.as-bytes (& s.plain)) (+ s.taken i))))
    (set! s.taken (+ s.taken n))
    (when
      (= s.taken (buf.len (& s.plain)))
      (record.clear-plaintext! (&mut s.plain))
      (set! s.taken 0))
    n))

;: Receive authenticated application bytes into `out`. Each transport attempt
;: is charged one unit of `limits.work`; when the budget is spent before
;: application data arrives (for example behind a stream of session tickets),
;: the result is `TlsWouldBlock` and every buffered byte is kept. An empty
;: view returns progress zero without I/O.
(define (read [s : TlsStream] [out : (&mut bytes)] [limits : net.NetLimits]) : TlsStreamIo
  (when
    (= (buf.bytes-mut-length out) 0)
    (return (TlsStreamIo (TlsProgress 0) s)))
  (let
    [left limits.work]
    (while true
      (when
        (> (buf.len (& s.plain)) 0)
        (let
          [n (take-plain! (&mut s) out)]
          (return (TlsStreamIo (TlsProgress n) s))))
      (when
        (failed? (& s))
        (return (TlsStreamIo (TlsFailed (failure (& s))) s)))
      (match (tls.poll (& s.client))
        [(tls.ApplicationAvailable _)
          (wire.buffer-append!
            (&mut s.plain)
            (tls.application-data (& s.client))
            0
            (buf.bytes-length (tls.application-data (& s.client))))
          (tls.consume! (&mut s.client))]
        [(tls.PeerClosed) (return (TlsStreamIo (TlsEnd) s))]
        [(tls.UpdateResponseDue)
          (set! s.client (tls.prepare-write s.client))
          (set! s (settle s))]
        [_
          (when (<= left 0) (return (TlsStreamIo (TlsWouldBlock) s)))
          (set! s (pump s (slice limits left)))
          (set! left (- left 1))
          (match s.pump
            [(Blocked _) (return (TlsStreamIo (TlsWouldBlock) s))]
            [(Advanced) unit])]))
    (TlsStreamIo (TlsFailed (InternalFailure)) s)))

;: Seal a prefix of `source` into one record and try to send it, charging each
;: transport attempt one unit of `limits.work`. Accepted bytes are committed
;: even if the send would block or the budget is spent; the next operation
;: drains them first. An empty view returns progress zero.
(define (write [s : TlsStream] [source : (& bytes)] [limits : net.NetLimits]) : TlsStreamIo
  (when
    (= (buf.bytes-length source) 0)
    (return (TlsStreamIo (TlsProgress 0) s)))
  (let
    [accepted : i64 0]
    [left limits.work]
    (while true
      (when
        (failed? (& s))
        (return (TlsStreamIo (TlsFailed (failure (& s))) s)))
      (let
        [pending (buf.bytes-length (tls.pending (& s.client)))]
        (cond
          [(and (= accepted 0) (= pending 0))
            (set! s.client (tls.write s.client source))
            (set! accepted (tls.consumed-input (& s.client)))
            (set! s (settle s))
            (when
              (and
                (= accepted 0)
                (not (failed? (& s)))
                (= (buf.bytes-length (tls.pending (& s.client))) 0))
              (return
                (TlsStreamIo
                  (TlsFailed (InternalFailure))
                  (fail s (InternalFailure)))))]
          [(= pending 0) (return (TlsStreamIo (TlsProgress accepted) s))]
          [else
            (when
              (<= left 0)
              (return
                (TlsStreamIo
                  (if (> accepted 0)
                    (TlsProgress accepted)
                    (TlsWouldBlock))
                  s)))
            (set! s (pump s (slice limits left)))
            (set! left (- left 1))
            (match s.pump
              [(Blocked _)
                (return
                  (TlsStreamIo
                    (if (> accepted 0)
                      (TlsProgress accepted)
                      (TlsWouldBlock))
                    s))]
              [(Advanced) unit])])))
    (TlsStreamIo (TlsFailed (InternalFailure)) s)))

;: Send close_notify after pending output, shut down the TCP write half and
;: close the socket. Draining is charged to `limits.work` like `connect`. A
;: failed stream reports its original error.
(define (close [s : TlsStream] [limits : net.NetLimits]) : TlsClose
  (let
    [left limits.work]
    (while true
      (when
        (failed? (& s))
        (let
          [error (failure (& s))]
          (abort s)
          (return (TlsCloseFailed error))))
      (let
        [pending (buf.bytes-length (tls.pending (& s.client)))]
        (cond
          [(> pending 0)
            (set! s (bounded-pump s limits left))
            (set! left (- left 1))]
          [(not (tls.local-closed? (& s.client)))
            (set! s.client (tls.close-write s.client))
            (set! s (settle s))
            (when
              (and
                (not (failed? (& s)))
                (not (tls.local-closed? (& s.client)))
                (= (buf.bytes-length (tls.pending (& s.client))) 0))
              (set! s (fail s (InternalFailure))))]
          [else
            (let
              [_ (net.tcp-stream-shutdown! (&mut s.tcp) (net.ShutdownWrite))]
              unit)
            (abort s)
            (return (TlsClosed))])))
    (abort s)
    (TlsCloseFailed (InternalFailure))))

;: Short diagnostic for `error`; it never contains peer or key bytes.
(define (error-message [error : (& TlsError)]) : String
  (match error
    [(InvalidServerName _) "invalid server name"]
    [(InvalidConfiguration) "invalid TLS configuration"]
    [(RandomUnavailable) "system randomness unavailable"]
    [(ClockUnavailable) "system clock unavailable"]
    [(CertificateRejected why)
      (match why
        [(verify.UntrustedChain) "certificate chain has no trusted root"]
        [(verify.PathRejected (path.Validity))
          "certificate outside its validity period"]
        [(verify.UnsupportedAlgorithm)
          "certificate chain uses an unsupported signature algorithm"]
        [(verify.UnsupportedKey) "certificate has an unsupported public key"]
        [(verify.IdentityMismatch) "certificate does not match the server name"]
        [_ "certificate rejected"])]
    [(VersionRefused) "peer does not support TLS 1.3"]
    [(ProtocolFailure _) "TLS protocol failure"]
    [(PeerFailure _) "peer sent a fatal TLS alert"]
    [(Truncated) "connection closed without close_notify"]
    [(TimedOut) "TLS operation timed out"]
    [(Canceled) "TLS operation canceled"]
    [(TransportFailure _) "TCP transport failure"]
    [(InternalFailure) "internal TLS stream failure"]))