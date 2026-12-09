;; git_ssh_login_core.tl - Log in to an SSH endpoint with the sources
;; `stdlib.ssh_sources` selects (#11020), so a native Git fetch needs only the
;; remote URL and a policy.
;;
;; Each candidate credential runs on a fresh connection: the SSH_AUTH_SOCK
;; agent, then `id_ed25519` and `id_rsa`. A refused or unusable credential
;; moves on to the next one; a host, dial or transport failure stops the
;; login. When every credential fails, the last failure is reported. An
;; Unknown host is enrolled only as `ssh_sources.enroll!` allows, and the
;; login then starts over once under the updated known_hosts source.
;;
;; The login composes `ssh_client` with every credential backend, which is
;; why it lives here rather than in the stdlib.
(import stdlib.byte_buf as buf)
(import stdlib.local_ipc as ipc)
(import stdlib.net.connect)
(import stdlib.net.resolver_config)
(cfg linux (import stdlib.net.resolver_linux as native))
(cfg windows (import stdlib.net.resolver_windows as native))
(import stdlib.net.resolver_policy as family)
(import stdlib.ssh_agent as agent)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_sources as sources)
(import stdlib.ssh_key_login as key_login)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  git_ssh_login_core.ed25519_login) as ed25519_keys)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.RsaContext r)
  adapter.rsa-enumerate!
  adapter.rsa-sign!
  adapter.rsa-close!
  git_ssh_login_core.rsa_login) as rsa_keys)
(import (key_login.login
  stdlib.ssh_agent
  (adapter.Context r)
  adapter.agent-enumerate!
  adapter.agent-sign!
  adapter.agent-close!
  git_ssh_login_core.agent_login) as agent_keys)

;: Why a login stopped. No variant carries a path, host or file byte.
(defenum Failure
  (InvalidRemote)
  (SourcesFailed sources.Failure)
  (ResolverUnavailable)
  (DialFailed)
  (LoginRefused ssh.Failure))

;: Stable, credential-free label for a failure.
(define (failure-label [f : (& Failure)]) : String
  (match f
    [(InvalidRemote) "invalid SSH remote"]
    [(SourcesFailed why) (sources.failure-label why)]
    [(ResolverUnavailable) "system resolver configuration unavailable"]
    [(DialFailed) "TCP connect failed"]
    [(LoginRefused why) (ssh.failure-label why)]))

;: The outcome of one credential: a session, a failure that moves on to the
;: next credential, or one that stops the login.
(defenum Attempt
  (:cleanup close-attempt)
  (:must-use)
  (Done ssh.Session (:owned))
  (Next Failure)
  (Stop Failure))

;: Classify a login outcome. Refused or unusable credentials move on.
(define (attempt-of [c : ssh.Connected]) : Attempt
  (match c
    [(Connected live) (Done live)]
    [(NotConnected why)
      (if (match (& why)
        [(AuthRefused _) true]
        [(CredentialFailed _) true]
        [_ false])
        (Next (LoginRefused why))
        (Stop (LoginRefused why)))]))

;: The configuration of one connection, starting now.
(define (connect-config [p : (& sources.Policy)]) : ssh.Config
  (ssh.config (+ (ssh.now) p.connect-ms) p.canceled))

;: A socket dialed to the endpoint, or why not.
(defenum Dialed
  (:cleanup close-dialed)
  (:must-use)
  (DialedTo ssh.Socket (:owned))
  (NotDialed Failure))

;: A resolver for the endpoint's host. An IP literal needs no name service,
;: so it opens over an empty configuration instead of the system's resolv.conf
;: and hosts files, which may hold lines the resolver does not accept.
(define (open-resolver [endpoint : (& ssh.Endpoint)]) : native.OpenResult
  (match (family.parse-host (& endpoint.host))
    [(Literal _)
      (let
        [servers : (Array resolver_config.Nameserver 0)
          (make-array resolver_config.Nameserver 0)]
        [suffixes : (Array String 0) (make-array String 0)]
        (native.open
          (resolver_config.from-explicit
            (& servers)
            (& suffixes)
            (buf.str-as-bytes "")
            1000)))]
    [_ (native.open-system)]))

;: Resolve and connect to the endpoint's host and port.
(define (dial
  [resolver : (&mut native.Resolver)]
  [endpoint : (& ssh.Endpoint)]
  [conf : (& ssh.Config)]) : Dialed
  (match (ssh.connect-port endpoint)
    [(NoPort) (NotDialed (LoginRefused (ssh.Failure.InvalidRequest)))]
    [(TcpPort port)
      (match (native.resolve-and-connect!
        resolver
        (& endpoint.host)
        port
        (connect.Request (family.V6ThenV4) conf.deadline conf.work 16)
        conf.canceled)
        [(Stopped _ _) (NotDialed (DialFailed))]
        [(Connected stream _) (DialedTo (ssh.socket stream conf))])]))

;: Try one candidate on a fresh connection.
(define (try-candidate
  [c : (& sources.Candidate)]
  [resolver : (&mut native.Resolver)]
  [endpoint : (& ssh.Endpoint)]
  [known : (& (Slice buf.ByteBuf))]
  [p : (& sources.Policy)]) : Attempt
  (match (sources.open-candidate p c (ssh.now))
    [(NotOpened why) (Next (SourcesFailed why))]
    [(AgentOpened connection)
      (with
        ([live connection ipc.cleanup-local-ipc-connection])
        (let
          [conf (connect-config p)]
          (match (dial resolver endpoint (& conf))
            [(NotDialed why) (Stop why)]
            [(DialedTo s)
              (attempt-of
                (agent_keys.login
                  s
                  endpoint
                  known
                  (agent.context (&mut live) (& (credentials.default-limits)))
                  (& conf)))])))]
    [(KeyOpened key)
      (with
        ([owned key private_key.close-key])
        (let
          [conf (connect-config p)]
          (match (dial resolver endpoint (& conf))
            [(NotDialed why) (Stop why)]
            [(DialedTo s)
              (attempt-of
                (ed25519_keys.login
                  s
                  endpoint
                  known
                  (private_key.context (&mut owned))
                  (& conf)))])))]
    [(RsaKeyOpened key)
      (with
        ([owned key private_key.close-rsa-key])
        (let
          [conf (connect-config p)]
          (match (dial resolver endpoint (& conf))
            [(NotDialed why) (Stop why)]
            [(DialedTo s)
              (attempt-of
                (rsa_keys.login
                  s
                  endpoint
                  known
                  (private_key.rsa-context (&mut owned))
                  (& conf)))])))]))

;: Enroll the Unknown host a failure refused, as the policy allows. Returns
;: none when nothing was enrolled and the failure should be reported as is.
(defenum Enrolled
  (EnrolledHost)
  (NotEnrolled)
  (EnrollFailed sources.Failure))

;: Enroll the host of an Unknown-host failure through `sources.enroll!`.
(define (enroll-unknown [p : (& sources.Policy)] [f : (& Failure)]) : Enrolled
  (match f
    [(LoginRefused (HostNotTrusted trust))
      (match (& trust.decision)
        [(Unknown e)
          (match (sources.enroll!
            p
            (& e.lookup-token)
            (& e.key-format)
            (& e.key-base64))
            [(Enrolled) (EnrolledHost)]
            [(NotEnrolled (EnrollRefused)) (NotEnrolled)]
            [(NotEnrolled why) (EnrollFailed why)])]
        [_ (NotEnrolled)])]
    [_ (NotEnrolled)]))

;: An authenticated session, or why the login stopped. A failure has closed
;: every connection it opened.
(defenum Login
  (:cleanup close-login)
  (:must-use)
  (LoggedIn ssh.Session (:owned))
  (LoginFailed Failure))

;: Log in to the endpoint with the policy's sources.
(define (login [endpoint : (& ssh.Endpoint)] [p : (& sources.Policy)]) : Login
  (let
    [tried (sources.candidates p)]
    (when
      (= (array-length tried) 0)
      (return (LoginFailed (SourcesFailed (sources.NoCredential)))))
    (match (open-resolver endpoint)
      [(OpenFailed _) (LoginFailed (ResolverUnavailable))]
      [(Opened state)
        (let
          [resolver state]
          [enrolled : bool false]
          [last : Failure (SourcesFailed (sources.NoCredential))]
          (while true
            (let
              [source
                (match (sources.known-hosts p)
                  [(KnownHostsLoaded bytes) bytes]
                  [(KnownHostsFailed why)
                    (return (LoginFailed (SourcesFailed why)))])]
              [known (array source)]
              [restart : bool false]
              (for [c (& tried)]
                (unless
                  restart
                  (match (try-candidate c (&mut resolver) endpoint (& known) p)
                    [(Done live) (return (LoggedIn live))]
                    [(Next why) (set! last why)]
                    [(Stop why)
                      (when enrolled (return (LoginFailed why)))
                      (match (enroll-unknown p (& why))
                        [(EnrolledHost) unit]
                        [(NotEnrolled) (return (LoginFailed why))]
                        [(EnrollFailed failure)
                          (return (LoginFailed (SourcesFailed failure)))])
                      (set! enrolled true)
                      (set! restart true)])))
              (unless restart (return (LoginFailed last)))))
          (LoginFailed last))])))