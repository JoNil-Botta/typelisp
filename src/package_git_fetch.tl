;; Native acquisition of one GitHub package dependency (#7081). The pin is
;; resolved and fetched by the native coordinator over smart HTTP(S), and only
;; the verified commit's tree is written into the stage that the caller's cache
;; transaction owns, admits and publishes. No Git process runs.
;;
;; `origin` is the user's `github-origin` setting, or empty. It changes only
;; where a fetch connects: the remote stays the canonical GitHub URL in locks
;; and cache keys, and every fetched commit is verified against its pin.
(import git_acquire_core as acquire)
(import git_acquire_http_core as acquire_http)
(import git_checkout_inventory_core as inv)
(import git_checkout_materialize_core as checkout)
(import git_checkout_plan_core as plan)
(import git_http_transport_core as gh)
(import git_object_core as git)
(import stdlib.fs_rooted as rooted)
(import stdlib.io)
(import stdlib.net)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config)
(cfg (not windows) (import stdlib.net.resolver_config_linux as system_dns))
(cfg windows (import stdlib.net.resolver_config_windows as system_dns))
(import stdlib.net.resolver_socket)
(cfg (not windows) (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))
(import stdlib.net.url)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define github-prefix : String
  "https://github.com")

;; One fetch, from discovery to the staged checkout, finishes within this.
(define fetch-budget-ms : i64
  600000)

;; How a remote is reached. SSH remotes (#11282) add their own variant.
(defenum Transport
  (Https url.HttpUrl))

(defenum ResultTransport
  (:must-use)
  (Ok Transport)
  (Err String))

;; The verified commit, its commit object and the inventory of the staged tree.
(defstruct Checkout
  (commit String)
  (raw String)
  (inventory inv.GitCheckoutInventory))

(defenum ResultCheckout
  (:must-use)
  (Ok Checkout)
  (Err String))

(defenum ResultCommit
  (:must-use)
  (Ok String)
  (Err String))

(define (transport [remote : (& str)] [origin : (& str)]) : ResultTransport
  (let
    [size : i64 (string.string-length (& github-prefix))]
    (unless
      (and
        (> (string.string-length remote) size)
        (string.is-string-prefix-at remote (& github-prefix) 0)
        (= (string.string-ref remote size) '/'))
      (return (Err "remote is not a canonical GitHub URL")))
    (let
      [text : String
        (if (string.eq origin "")
          (string.copy remote)
          (str_cat.str-cat
            (string.copy origin)
            (string.substring
              remote
              size
              (- (string.string-length remote) size))))]
      (match (url.parse-http-url (& text) (url.default-url-limits))
        [(HttpUrlOk parsed) (Ok (Https parsed))]
        [(HttpUrlErr _) (Err "remote is not a valid HTTP(S) URL")]))))

(define (selector [kind : (& str)] [value : (& str)]) : git.GitRevSelector
  (cond
    [(string.eq kind "branch")
      (git.Branch (str_cat.str-cat "refs/heads/" (string.copy value)))]
    [(string.eq kind "tag")
      (git.GitRevSelector.Tag
        (str_cat.str-cat "refs/tags/" (string.copy value)))]
    [else (git.ExactId (string.copy value))]))

(define (request [kind : (& str)] [value : (& str)]) : acquire.Request
  (acquire.Request (selector kind value) (acquire.Any) (acquire.default-limits)))

;; The closed cause of a failed connection, without origin or peer bytes.
(define (connect-fault [kind : (& connector.HttpTransportErrorKind)]) : acquire.ConnectFault
  (match kind
    [(or (DnsInvalidName) (DnsNotFound) (DnsNoData) (DnsFailed))
      (acquire.ConnectFault.Dns)]
    [(ConnectRefused) (acquire.ConnectFault.Refused)]
    [(ConnectUnreachable) (acquire.ConnectFault.Unreachable)]
    [(TimedOut) (acquire.ConnectFault.TimedOut)]
    [(or (TlsHandshakeFailed) (TlsTruncated) (TlsAlertReceived))
      (acquire.ConnectFault.TlsHandshake)]
    [(or (TlsTrustUnavailable) (TlsUntrusted) (TlsIdentityMismatch)
         (TlsCertificateInvalid))
      (acquire.ConnectFault.TlsVerify)]
    [_ (acquire.ConnectFault.Other)]))

(define (connect-text [fault : (& acquire.ConnectFault)]) : String
  (match fault
    [(Dns) "the remote's host name did not resolve"]
    [(Refused) "the remote refused the connection"]
    [(Unreachable) "the remote is unreachable"]
    [(TlsHandshake) "the TLS handshake with the remote failed"]
    [(TlsVerify) "the remote's TLS certificate failed verification"]
    [(TimedOut) "connecting to the remote timed out"]
    [(Other) "could not connect to the remote"]))

;; A fresh connection per call: DNS from the fetch's system configuration,
;; then TCP, then verified TLS for `https` against the platform trust store.
(define (connect
  [repository : (& url.HttpUrl)]
  [dns-config : (& resolver_config.ResolverConfigResult)]
  [deadline : i64]
  [keep-going : (-> bool)]) : acquire_http.Connection
  (let
    [canceled
      (lambda () : bool
        (not (keep-going)))]
    [origin : url.HttpOrigin (url.http-url-origin repository)]
    [adapter : net.NetAdapter (sockets.adapter)]
    [session : connector.HttpTlsSession
      (connector.tls-session
        (connector.HttpTlsVerified (connector.tls-profile-system)))]
    (match (resolver.open
      (resolver_config.clone-resolver-config-result dns-config)
      0)
      [(OpenFailed _) (Unavailable (acquire.ConnectFault.Dns))]
      [(Opened state)
        (let
          [dns : resolver.Resolver state]
          (match (connector.connect-origin-tls!
            (&mut dns)
            (& origin)
            (connector.default-connector-config)
            (&mut session)
            (resolver_socket.capabilities (& adapter) canceled))
            [(HttpConnectOk stream)
              (let
                [connected : connector.HttpConnectedStream stream]
                (connector.connected-stream-set-limits!
                  (&mut connected)
                  (net.NetLimits (net.Deadline deadline) canceled 1024))
                (Open (connector.connected-stream-into-connection connected)))]
            [(HttpConnectErr error)
              (Unavailable (connect-fault (& error.kind)))]))])))

(define (link [repository : url.HttpUrl] [keep-going : (-> bool)]) : acquire_http.Link
  (let
    [deadline : i64 (+ (sockets.now-ms 0) fetch-budget-ms)]
    (acquire_http.Link
      repository
      (gh.git-http-default-limits)
      ;; One system DNS load per fetch, shared by its connections.
      (system_dns.load-system)
      (lambda ([target : (& url.HttpUrl)]
        [dns : (& resolver_config.ResolverConfigResult)]) : acquire_http.Connection
        (connect target dns deadline keep-going))
      (lambda ([_interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
        (cond
          [(not (keep-going)) (exchange.HttpExchangeCancel)]
          [(>= (sockets.now-ms 0) deadline) (exchange.HttpExchangeTimeout)]
          [else (exchange.HttpExchangeContinue)]))
      keep-going)))

(define (fault-text [fault : (& acquire.Fault)]) : String
  (match fault
    [(Connect why) (connect-text why)]
    [(Io) "the connection to the remote failed"]
    [(Refused) "the remote refused the connection"]
    [(HttpStatus) "the remote answered with an HTTP error status"]
    [(Redirect) "the remote redirected, which is not followed"]
    [(Authentication) "the remote requires authentication"]
    [(Framing) "the remote sent a malformed response"]
    [(TimedOut) "the fetch timed out"]
    [(ExitStatus) "the remote exited with an error"]))

(define (error-text [error : (& acquire.Error)]) : String
  (match error
    [(InvalidLimits) "invalid fetch limits"]
    [(Capability _) "the remote's capabilities do not match the pin"]
    [(InvalidPin) "invalid pin"]
    [(Unadvertised) "the pinned ref does not exist on the remote"]
    [(Unborn) "the pinned ref has no commit"]
    [(SymbolicRef) "the pinned ref is symbolic"]
    [(InvalidPeel) "the pinned tag does not name a commit"]
    [(WrongKind) "the pin does not name a commit"]
    [(ObjectVerification) "a fetched object failed verification"]
    [(Protocol _) "the remote violated the Git protocol"]
    [(Pack _) "the fetched pack failed verification"]
    [(Transport fault) (fault-text fault)]
    [(Remote) "the remote reported an error"]
    [(WireLimit) "the remote's response exceeds the fetch limit"]
    [(RequestLimit) "the fetch request exceeds its limit"]
    [(Cancelled) "the fetch was cancelled"]
    [(Plan _) "the commit's tree cannot be checked out safely"]
    [(Materialize _) "the checkout could not be written"]
    [(Inventory) "the checkout inventory is invalid"]))

(define (phase-text [phase : (& acquire.Phase)]) : String
  (match phase
    [(Resolving) "resolving the pin"]
    [(Negotiating) "negotiating the fetch"]
    [(Fetching) "fetching"]
    [(Verifying) "verifying the pack"]
    [(Planning) "planning the checkout"]
    [(Materializing) "writing the checkout"]
    [(Indexing) "indexing the checkout"]
    [(Done) "finishing"]))

(define (failure-text [error : (& acquire.Error)] [phase : (& acquire.Phase)]) : String
  (str_cat.str-cat
    "native fetch failed while "
    (phase-text phase)
    ": "
    (error-text error)))

(define (ignore-event [_event : acquire.Event]) : unit
  unit)

;; Fetch the pin and write its verified tree into `stage`. The stage is never
;; published or removed here.
(define (checkout!
  [remote : (& str)]
  [origin : (& str)]
  [kind : (& str)]
  [value : (& str)]
  [stage : (& rooted.Directory)]
  [keep-going : (-> bool)]) : ResultCheckout
  (match (transport remote origin)
    [(Err message) (Err message)]
    [(Ok (Https repository))
      (let
        [report : acquire.Report (acquire.new-report)]
        [fetched : acquire.ResultVerified
          (acquire_http.fetch
            (link repository keep-going)
            (request kind value)
            (&mut report)
            ignore-event)]
        (match (acquire.fetch-checkout!
          fetched
          report
          (plan.v1-limits)
          (checkout.Options false)
          stage
          (lambda () : bool
            (not (keep-going)))
          ignore-event)
          [(Ok acquired)
            (Ok
              (Checkout
                (string.copy (& acquired.commit.hex))
                acquired.raw
                acquired.inventory))]
          [(Err failure)
            (Err (failure-text (& failure.error) (& failure.report.phase)))]))]))

;; A branch or tag pin's commit from the remote's listing alone: nothing is
;; fetched, staged or admitted.
(define (resolve
  [remote : (& str)]
  [origin : (& str)]
  [kind : (& str)]
  [value : (& str)]) : ResultCommit
  (match (transport remote origin)
    [(Err message) (Err message)]
    [(Ok (Https repository))
      (let
        [report : acquire.Report (acquire.new-report)]
        [keep-going
          (lambda () : bool
            true)]
        (match (acquire_http.resolve
          (link repository keep-going)
          (request kind value)
          (&mut report))
          [(Ok id) (Ok (string.copy (& id.hex)))]
          [(Err error) (Err (failure-text (& error) (& report.phase)))]))]))

(test
  package-git-fetch-connect-fault
  (unless
    (and
      (string.eq
        (& (connect-text (& (connect-fault (& (connector.TlsUntrusted))))))
        "the remote's TLS certificate failed verification")
      (string.eq
        (&
          (connect-text (& (connect-fault (& (connector.TlsIdentityMismatch))))))
        "the remote's TLS certificate failed verification")
      (string.eq
        (&
          (connect-text (& (connect-fault (& (connector.TlsHandshakeFailed))))))
        "the TLS handshake with the remote failed")
      (string.eq
        (& (connect-text (& (connect-fault (& (connector.DnsNotFound))))))
        "the remote's host name did not resolve")
      (string.eq
        (& (connect-text (& (connect-fault (& (connector.ConnectRefused))))))
        "the remote refused the connection")
      (string.eq
        (& (connect-text (& (connect-fault (& (connector.TimedOut))))))
        "connecting to the remote timed out")
      (string.eq
        (&
          (fault-text
            (&
              (acquire.Fault.Connect
                (connect-fault (& (connector.TlsUntrusted)))))))
        "the remote's TLS certificate failed verification"))
    (io.panic "package git fetch: connect fault mapping")))