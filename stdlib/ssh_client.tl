;# Authenticated SSH client over TCP (#6977): over a connected stream, run the
;# strict known_hosts key exchange, drive public-key userauth for any
;# ssh_credentials provider and hand back the ssh-connection capability for
;# one exec channel. An `ssh_key_login.login` module answers the steps from one
;# credential backend, such as an Ed25519 or RSA OpenSSH key.
;#
;# Derive the Endpoint from the caller's parsed remote before dialing. Its
;# host, kind and port are the only known_hosts lookup identity; a resolved
;# address or socket peer never substitutes for it. Only a Trusted decision
;# admits the host. Every other decision fails with HostNotTrusted and its
;# redacted fingerprint. This module never enrolls or rewrites a known_hosts
;# source. The caller acquires each source, reads the key file and supplies
;# one absolute monotonic deadline in milliseconds and a cancellation probe.
;# Dial the endpoint's host and `connect-port` with the platform resolver's
;# `resolve-and-connect!`, box the stream with `socket`, then `begin-login`.
;#
;# A Socket owns the stream in arena storage at a stable address that the
;# transport's I/O callbacks borrow. Open the transport in the arena that
;# holds the Socket, as `open` does, and keep the Socket until everything
;# built over that transport is closed. A Socket dropped early closes the
;# stream; the transport then fails with a stream error. Idle transports wait
;# in `wait!`: a read interest blocks on a deadline-bounded peek.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.crypto_x25519 as x25519)
(import stdlib.net)
(import stdlib.ssh_auth_policy as auth)
(import stdlib.ssh_client_transport as client)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.ssh_known_hosts_hash as hashed)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.string)
(import stdlib.time)

;: The requested endpoint and login user, as parsed from the caller's remote.
(defstruct Endpoint
  (user String)
  (host String)
  (kind parse.KnownHostsHostKind)
  (port i64))

;: One absolute monotonic deadline in milliseconds, a cancellation probe and
;: the work allowance of each bounded call. Transport and userauth use their
;: bounded default limits.
(defstruct Config
  (deadline i64)
  (canceled (-> bool))
  (work i64))

;: The configuration for a deadline and cancellation probe.
(define (config [deadline : i64] [canceled : (-> bool)]) : Config
  (Config deadline canceled 1000000))

;: The host decision that refused admission and the offered key's SHA256 fingerprint.
(defstruct HostTrust
  (decision hosts.Decision)
  (fingerprint String))

;: Why connecting stopped. No variant carries a path, host name or key byte.
(defenum Failure
  (InvalidRequest)
  (TimedOut)
  (Cancelled)
  (HostPolicyInvalid)
  (HostNotTrusted HostTrust)
  (ExchangeRefused client.Refusal)
  (TransportFailed tr.Failure)
  (CredentialFailed credentials.Failure)
  (AuthRefused auth.AuthError)
  (AuthProtocol))

;: Stable, credential-free label for a failure.
(define (failure-label [f : (& Failure)]) : String
  (match f
    [(InvalidRequest) "invalid request"]
    [(TimedOut) "timed out"]
    [(Cancelled) "cancelled"]
    [(HostPolicyInvalid) "known_hosts policy invalid"]
    [(HostNotTrusted trust)
      (match (& trust.decision)
        [(Unknown _) "host key unknown"]
        [(Changed) "host key changed"]
        [(Revoked) "host key revoked"]
        [_ "host key not trusted"])]
    [(ExchangeRefused _) "key exchange refused"]
    [(TransportFailed _) "transport failed"]
    [(CredentialFailed why) (credentials.failure-label (copy-credential why))]
    [(AuthRefused _) "authentication refused"]
    [(AuthProtocol) "authentication protocol failure"]))

;: An owned copy of a borrowed credential failure.
(define (copy-credential [f : (& credentials.Failure)]) : credentials.Failure
  (match f
    [(Unavailable) (credentials.Unavailable)]
    [(Locked) (credentials.Locked)]
    [(Refused) (credentials.Refused)]
    [(Unsupported) (credentials.Unsupported)]
    [(Stale) (credentials.Stale)]
    [(Canceled) (credentials.Canceled)]
    [(ResourceLimit) (credentials.ResourceLimit)]
    [(Deadline) (credentials.Deadline)]
    [(InvalidState) (credentials.InvalidState)]
    [(Corrupt) (credentials.Corrupt)]))

;: The current monotonic time in milliseconds, or -1 when the clock failed.
(define (now) : i64
  (match (time.monotonic-ms)
    [(OkTimeMs milliseconds) milliseconds]
    [_ -1]))

;: Whether the deadline has passed or the clock failed.
(define (expired? [deadline : i64]) : bool
  (let
    [at (now)]
    (or (< at 0) (>= at deadline))))

;: The stream with its deadline, cancellation probe and one-byte peek buffer.
(defstruct Link
  (:cleanup close-link)
  (stream net.TcpStream (:owned))
  (deadline i64)
  (canceled (-> bool))
  (probe buf.ByteBuf))

;: Clean up the boxed link: close its stream once.
(define (release-link [b : (Box Link)]) : unit
  (close-link (deref b)))

;: Exclusive owner of one connected stream at a stable arena address.
(defstruct Socket
  (:cleanup close-socket)
  (link (Box Link) (:cleanup release-link) (:opaque)))

;: Box a connected stream for the caller's deadline and cancellation probe.
(define (socket [stream : net.TcpStream] [conf : (& Config)]) : Socket
  (Socket
    (box
      (Link
        stream
        conf.deadline
        conf.canceled
        (buf.from-array (__tl_make-array u8 1))))))

;: Replace the deadline every later I/O call and wait observes.
(define (set-deadline! [s : (&mut Socket)] [deadline : i64]) : unit
  (set! (deref s.link).deadline deadline))

;: The address of the boxed link: the transport's I/O context.
(define (link-address [b : (& (Box Link))]) : i64
  (unsafe
    (ptr-read (ptr-read (ptr-cast (ptr-addr-of b) : (Ptr (Ptr i64)))))))

;: Translate one nonblocking socket result into a transport I/O attempt.
(define (io-step [result : net.NetIoResult]) : tr.Io
  (match result.status
    [(Ok)
      (if result.eof?
        (Eof)
        (Progress result.count))]
    [(Err why)
      (match why.kind
        [(WouldBlock) (WouldBlock)]
        [_ (IoFailed why.code)])]))

;: One nonblocking read into the transport's buffer.
(define (read-link [link : (&mut Link)] [output : (&mut out bytes)]) : tr.Io
  (io-step
    (net.tcp-stream-try-read!
      (&mut link.stream)
      output
      0
      (buf.bytes-mut-length output))))

;: One nonblocking write of the transport's frame.
(define (write-link [link : (&mut Link)] [input : (& in bytes)]) : tr.Io
  (io-step
    (net.tcp-stream-try-write!
      (&mut link.stream)
      input
      0
      (buf.bytes-length input))))

;: Close the stream; the Socket's later cleanup is harmless.
(define (close-stream-of [link : (&mut Link)]) : unit
  (match (net.tcp-stream-close! (&mut link.stream))
    [_ unit]))

;: True cancels the transport: the probe fired or the deadline passed.
(define (stop-link? [link : (& Link)]) : bool
  (or (link.canceled) (expired? link.deadline)))

; The context is the address of a Link in Socket-owned arena storage. The
; transport calls these synchronously from the driving call; the arena that
; holds its buffers holds the Link, and a dropped Socket leaves a closed
; stream whose operations fail.
;: Duplex read callback over the link at the context address.
(define (read-stream [context : i64] [output : (&mut out bytes)]) : tr.Io
  (let
    [address : i64 context]
    (unsafe
      (read-link
        (ptr-read
          (ptr-cast (ptr-addr-of address) : (Ptr (&mut link-life Link))))
        output))))

;: Duplex write callback over the link at the context address.
(define (write-stream [context : i64] [input : (& in bytes)]) : tr.Io
  (let
    [address : i64 context]
    (unsafe
      (write-link
        (ptr-read
          (ptr-cast (ptr-addr-of address) : (Ptr (&mut link-life Link))))
        input))))

;: Duplex close callback: close the link's stream once.
(define (close-stream [context : i64]) : unit
  (let
    [address : i64 context]
    (unsafe
      (close-stream-of
        (ptr-read
          (ptr-cast (ptr-addr-of address) : (Ptr (&mut link-life Link))))))))

;: Duplex checkpoint: true once cancelled or past the deadline.
(define (check-stream [context : i64]) : bool
  (let
    [address : i64 context]
    (unsafe
      (stop-link?
        (ptr-read (ptr-cast (ptr-addr-of address) : (Ptr (& link-life Link))))))))

;: Start a transport over the socket's stream with fresh randomness.
(define (open [s : (& Socket)] [limits : tr.Limits]) : tr.Start
  (tr.start
    (tr.duplex
      (link-address (& s.link))
      read-stream
      write-stream
      close-stream
      check-stream)
    random.fill-random!
    limits))

;: Block until the reported interest may progress or the deadline passes. A
;: read interest peeks one byte; a pure write interest yields for 1 ms.
(define (wait! [s : (&mut Socket)] [read : bool] [write : bool]) : unit
  (wait-link (&mut (deref s.link)) read write))

;: The endpoint's TCP port, or none when it is out of range.
(defenum Port
  (TcpPort u16)
  (NoPort))

;: The endpoint port to dial. Never cast an unchecked port.
(define (connect-port [endpoint : (& Endpoint)]) : Port
  (if (or (< endpoint.port 1) (> endpoint.port 65535))
    (NoPort)
    (TcpPort (cast endpoint.port : u16))))

;: Prepare strict known_hosts trust for the endpoint over the caller's sources.
(define (exchanger
  [endpoint : (& Endpoint)]
  [sources : (& (Slice buf.ByteBuf))]) : Exchanger
  (exchanger-with endpoint sources x25519.generate))

;: exchanger with a caller-selected X25519 ephemeral source.
(define (exchanger-with
  [endpoint : (& Endpoint)]
  [sources : (& (Slice buf.ByteBuf))]
  [ephemeral : (-> x25519.KeyResult)]) : Exchanger
  (let
    [identity (identity endpoint)]
    (match (hosts.prepare
      sources
      (parse.KnownHostsIdentity
        (string.copy (& identity.host))
        identity.kind
        identity.port)
      (& (hashed.default-limits)))
      [(Ready policy)
        (Exchanger
          (client.exchanger
            identity
            (client.known-hosts-trust policy)
            ephemeral))]
      [_ (NoExchanger (HostPolicyInvalid))])))

;: The exchange driver, or why the trust policy could not be prepared.
(defenum Exchanger
  (:cleanup close-exchanger)
  (:must-use)
  (Exchanger client.Exchanger (:owned))
  (NoExchanger Failure))

;: The known_hosts lookup identity of the requested endpoint.
(define (identity [endpoint : (& Endpoint)]) : parse.KnownHostsIdentity
  (parse.KnownHostsIdentity
    (string.copy (& endpoint.host))
    (match (& endpoint.kind)
      [(KnownHostsHostName) (parse.KnownHostsHostName)]
      [(KnownHostsHostIpv6) (parse.KnownHostsHostIpv6)])
    endpoint.port))

;: Owned copy of a host decision.
(define (copy-decision [d : (& hosts.Decision)]) : hosts.Decision
  (match d
    [(EndpointMismatch) (hosts.EndpointMismatch)]
    [(MalformedPolicy) (hosts.MalformedPolicy)]
    [(UnsupportedPolicy (Indeterminate))
      (hosts.UnsupportedPolicy (hosts.Indeterminate))]
    [(UnsupportedPolicy (CertificateAuthorityOnly))
      (hosts.UnsupportedPolicy (hosts.CertificateAuthorityOnly))]
    [(Revoked) (hosts.Revoked)]
    [(Trusted) (hosts.Trusted)]
    [(Changed) (hosts.Changed)]
    [(UnsupportedKeyFormat) (hosts.UnsupportedKeyFormat)]
    [(Unknown e)
      (hosts.Unknown
        (hosts.Enrollment
          (string.copy (& e.lookup-token))
          (string.copy (& e.key-format))
          (string.copy (& e.key-base64))
          (string.copy (& e.guidance))))]))

;: Owned copy of an exchange refusal.
(define (copy-refusal [r : (& client.Refusal)]) : client.Refusal
  (match r
    [(NotRefused) (client.NotRefused)]
    [(Exchange e) (client.Exchange e)]
    [(Untrusted) (client.Untrusted)]
    [(HostChanged) (client.HostChanged)]
    [(EphemeralFailed) (client.EphemeralFailed)]
    [(OutOfOrder) (client.OutOfOrder)]))

;: Map a terminal transport failure; a cancelled transport reports which stop fired.
(define (transport-failure [why : tr.Failure] [conf : (& Config)]) : Failure
  (match why
    [(Canceled)
      (if (conf.canceled)
        (Cancelled)
        (TimedOut))]
    [_ (TransportFailed why)]))

;: The failure of a refused or failed exchange: trust first, then the refusal.
(define (exchange-failure
  [x : (& client.Exchanger)]
  [why : tr.Failure]
  [conf : (& Config)]) : Failure
  (match (client.refusal x)
    [(NotRefused) (transport-failure why conf)]
    [(Untrusted)
      (match (client.trust-report x)
        [(KnownHostsReport report)
          (HostNotTrusted
            (HostTrust
              (copy-decision (& report.decision))
              (string.copy (& report.fingerprint))))]
        [(NoTrustReport) (ExchangeRefused (client.Untrusted))])]
    [_ (ExchangeRefused (copy-refusal (client.refusal x)))]))

;: Waits the driver uses while the transport is idle.
(defstruct Waiter
  (context i64)
  (wait (-> i64 bool bool unit)))

;: Wait on the socket whose link address is the context.
(define (socket-wait [context : i64] [read : bool] [write : bool]) : unit
  (let
    [address : i64 context]
    (unsafe
      (wait-link
        (ptr-read
          (ptr-cast (ptr-addr-of address) : (Ptr (&mut link-life Link))))
        read
        write))))

;: wait! over a borrowed link.
(define (wait-link [link : (&mut Link)] [read : bool] [write : bool]) : unit
  (cond
    [read
      (match (net.tcp-stream-peek!
        (&mut link.stream)
        (buf.as-mut-bytes (&mut link.probe))
        0
        1
        (net.NetLimits (net.Deadline link.deadline) link.canceled 1000000))
        [_ unit])]
    [write
      (match (time.sleep-ms 1)
        [_ unit])]
    [else unit]))

;: The waiter of a socket. Use it only while the socket lives.
(define (waiter [s : (& Socket)]) : Waiter
  (Waiter (link-address (& s.link)) socket-wait))

;: The trusted transport and its exchange driver, or the failure.
(defenum Handshake
  (:cleanup close-handshake)
  (:must-use)
  (Established tr.Transport (:owned) client.Exchanger (:owned))
  (HandshakeFailed Failure))

;: Drive the initial exchange to an established, trusted transport.
(define (handshake
  [transport : tr.Transport]
  [exchange : client.Exchanger]
  [w : (& Waiter)]
  [conf : (& Config)]) : Handshake
  (while true
    (let
      [step (client.progress transport exchange)]
      (set! transport step.transport)
      (set! exchange step.exchanger)
      (match step.event
        [(Established) (return (Established transport exchange))]
        [(Idle read write) (w.wait w.context read write)]
        [(Failed why)
          (let
            [failure (exchange-failure (& exchange) why conf)]
            (client.close-exchanger exchange)
            (tr.close transport)
            (return (HandshakeFailed failure)))]
        [_ unit])))
  (client.close-exchanger exchange)
  (tr.close transport)
  (HandshakeFailed (AuthProtocol)))

;: The ssh-connection capability and the exchange driver its rekeys need.
(defstruct Authenticated
  (:cleanup close-authenticated)
  (connection ua.Connection (:owned))
  (exchanger client.Exchanger (:owned)))

;: The failure of a stopped userauth.
(define (auth-failure [why : ua.Failure] [conf : (& Config)]) : Failure
  (match why
    [(TransportFailed cause) (transport-failure cause conf)]
    [(AuthFailed (Timeout)) (TimedOut)]
    [(AuthFailed (Canceled)) (Cancelled)]
    [(AuthFailed error) (AuthRefused error)]
    [_ (AuthProtocol)]))

;: Userauth in progress and the exchange driver its rekeys need.
(defstruct Userauth
  (:cleanup close-userauth)
  (client ua.Client (:owned))
  (exchanger client.Exchanger (:owned)))

;: What authentication needs next. Answer NeedIdentities with
;: `give-identities` or `refuse-identities` and NeedSignature with
;: `give-signature`, from any ssh_credentials provider: an OpenSSH key file,
;: another key kind or an agent. LoggedIn and LoginFailed are terminal.
(defenum AuthStep
  (:cleanup close-auth-step)
  (:must-use)
  (NeedIdentities Userauth (:owned))
  (NeedSignature Userauth (:owned) ua.SignRequest (:owned))
  (LoggedIn Authenticated (:owned))
  (LoginFailed Failure))

;: Close a stopped userauth and report its failure.
(define (stop [u : Userauth] [why : Failure]) : AuthStep
  (ua.close u.client)
  (client.close-exchanger u.exchanger)
  (LoginFailed why))

;: Drive userauth, answering exchange steps and idle waits, until it needs a
;: provider, succeeds or stops.
(define (resume [u : Userauth] [w : (& Waiter)] [conf : (& Config)]) : AuthStep
  (let
    [c u.client]
    [exchange u.exchanger]
    (while true
      (let
        [step (ua.progress c (now))]
        (set! c step.client)
        (match step.event
          [(Idle read write) (w.wait w.context read write)]
          [(NeedKexInit)
            (let
              [answer (client.init exchange (ua.transport (& c)))]
              (set! exchange answer.exchanger)
              (match answer.step
                [(Init bytes)
                  (unless
                    (ua.kex-init! (&mut c) (buf.as-bytes (& bytes)))
                    (set! c (ua.kex-reject c)))]
                [(Keys keys)
                  (tr.close-kex-keys keys)
                  (set! c (ua.kex-reject c))]
                [(Refuse) (set! c (ua.kex-reject c))]))]
          [(NeedKexReply)
            (let
              [answer (client.reply exchange (ua.transport (& c)))]
              (set! exchange answer.exchanger)
              (match answer.step
                [(Keys keys) (set! c (ua.kex-keys c keys))]
                [_ (set! c (ua.kex-reject c))]))]
          [(Enumerate) (return (NeedIdentities (Userauth c exchange)))]
          [(Sign request)
            (return (NeedSignature (Userauth c exchange) request))]
          [(Authenticated)
            (match (ua.connect c)
              [(Connected conn)
                (return (LoggedIn (Authenticated conn exchange)))]
              [(NotAuthenticated rest)
                (return (stop (Userauth rest exchange) (AuthProtocol)))])]
          [(Failed why)
            (return (stop (Userauth c exchange) (auth-failure why conf)))]
          [_ unit])))
    (stop (Userauth c exchange) (AuthProtocol))))

;: Continue after a provider answer, or stop on the failure it reported.
(define (answered
  [u : Userauth]
  [event : ua.Event]
  [w : (& Waiter)]
  [conf : (& Config)]) : AuthStep
  (match event
    [(Failed why) (stop u (auth-failure why conf))]
    [(Sign request)
      (ua.close-sign-request request)
      (resume u w conf)]
    [_ (resume u w conf)]))

;: Supply the provider's identity snapshot owed after NeedIdentities.
(define (give-identities
  [u : Userauth]
  [identities : (& (Slice credentials.Identity))]
  [w : (& Waiter)]
  [conf : (& Config)]) : AuthStep
  (let
    [event (ua.identities! (&mut u.client) identities (now))]
    (answered u event w conf)))

;: Report a failed enumeration owed after NeedIdentities.
(define (refuse-identities
  [u : Userauth]
  [why : credentials.Failure]
  [w : (& Waiter)]
  [conf : (& Config)]) : AuthStep
  (let
    [event (ua.enumeration-failed! (&mut u.client) why (now))]
    (answered u event w conf)))

;: Supply the signing result owed after NeedSignature. Sign `request`'s
;: `ua.preimage` with `ua.sign-algorithm` for the identity `ua.sign-token`
;: names in the provider's snapshot.
(define (give-signature
  [u : Userauth]
  [request : ua.SignRequest]
  [result : credentials.SignResult]
  [w : (& Waiter)]
  [conf : (& Config)]) : AuthStep
  (let
    [event (ua.signed! (&mut u.client) request result (now))]
    (answered u event w conf)))

;: Cancel authentication; the request names no identity of the snapshot.
(define (cancel-signature
  [u : Userauth]
  [request : ua.SignRequest]
  [w : (& Waiter)]
  [conf : (& Config)]) : AuthStep
  (ua.close-sign-request request)
  (let
    [event (ua.cancel! (&mut u.client) (now))]
    (answered u event w conf)))

;: Start public-key userauth for `user` on an established transport.
(define (start-userauth
  [transport : tr.Transport]
  [exchange : client.Exchanger]
  [user : String]
  [w : (& Waiter)]
  [conf : (& Config)]) : AuthStep
  (match (client.begin-userauth
    transport
    (auth.Config
      user
      (auth.default-order)
      (auth.default-limits)
      conf.deadline
      false)
    (now))
    [(UserauthFailed why)
      (client.close-exchanger exchange)
      (LoginFailed (auth-failure why conf))]
    [(NotReady t)
      (tr.close t)
      (client.close-exchanger exchange)
      (LoginFailed (AuthProtocol))]
    [(Authenticating c) (resume (Userauth c exchange) w conf)]))

;: The authenticated session: keep the socket while the connection lives.
(defstruct Session
  (:cleanup close-session)
  (socket Socket (:owned))
  (connection ua.Connection (:owned))
  (exchanger client.Exchanger (:owned)))

;: A session or the failure. A failure has closed the socket.
(defenum Connected
  (:cleanup close-connected)
  (:must-use)
  (Connected Session (:owned))
  (NotConnected Failure))

;: A trusted, keyed transport in userauth over the socket, or the failure.
;: A failure has closed the socket.
(defenum Begun
  (:cleanup close-begun)
  (:must-use)
  (Begun Socket (:owned) AuthStep (:owned))
  (BeginFailed Failure))

;: Run strict trust and the key exchange over a connected socket, then start
;: userauth for the endpoint's user. Drive the step with any provider, using
;: `(waiter (& socket))`, and pass LoggedIn to `session`.
(define (begin-login
  [s : Socket]
  [endpoint : (& Endpoint)]
  [sources : (& (Slice buf.ByteBuf))]
  [conf : (& Config)]) : Begun
  (let
    [w (waiter (& s))]
    (match (exchanger endpoint sources)
      [(NoExchanger why)
        (close-socket s)
        (BeginFailed why)]
      [(Exchanger x)
        (match (open (& s) (tr.default-limits))
          [(InvalidStart)
            (client.close-exchanger x)
            (close-socket s)
            (BeginFailed (InvalidRequest))]
          [(Started t)
            (match (handshake t x (& w) conf)
              [(HandshakeFailed why)
                (close-socket s)
                (BeginFailed why)]
              [(Established transport exchange)
                (let
                  [step
                    (start-userauth
                      transport
                      exchange
                      (string.copy (& endpoint.user))
                      (& w)
                      conf)]
                  (Begun s step))])])])))

;: The session of a terminal step: LoggedIn keeps the socket, anything else
;: closes it.
(define (session [s : Socket] [step : AuthStep]) : Connected
  (match step
    [(LoggedIn done) (Connected (Session s done.connection done.exchanger))]
    [(LoginFailed why)
      (close-socket s)
      (NotConnected why)]
    [(NeedIdentities u)
      (close-userauth u)
      (close-socket s)
      (NotConnected (AuthProtocol))]
    [(NeedSignature u request)
      (ua.close-sign-request request)
      (close-userauth u)
      (close-socket s)
      (NotConnected (AuthProtocol))]))