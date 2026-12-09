;# Where an SSH login finds its known_hosts source and its credential (#11020),
;# so a caller needs only the endpoint and a `Policy`.
;#
;# known_hosts: the policy's explicit override path replaces
;# `<home>/.ssh/known_hosts`; only one file is read. Reads stop one byte past
;# the size cap. A missing default file is an empty source: the host is then
;# Unknown and refused with its fingerprint. A missing override is an error.
;# A host is never trusted on first use. `enroll!` appends an Unknown host's
;# key only when the policy is interactive and opted into enrollment, and
;# `login` then reconnects once under the updated file.
;#
;# Credentials, in order: the agent named by SSH_AUTH_SOCK, trusted as given
;# (a failed connect falls back to the key files), then `<home>/.ssh/id_ed25519`
;# and `<home>/.ssh/id_rsa`. Each refused or unusable credential moves on to
;# the next one on a fresh connection; a host or transport failure stops.
;# An encrypted key asks the policy's passphrase callback only when the policy
;# is interactive; otherwise it fails as KeyLocked with the key's file name and
;# no prompt.
;#
;# Errors name a source kind or a default key file name, never a path, host
;# or file byte. Key file bytes are wiped once unlocked.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.local_ipc as ipc)
(cfg linux (import stdlib.local_ipc_linux as ipc_host))
(cfg windows (import stdlib.local_ipc_windows as ipc_host))
(import stdlib.net.connect)
(cfg linux (import stdlib.net.resolver_linux as native))
(cfg windows (import stdlib.net.resolver_windows as native))
(import stdlib.net.resolver_policy as family)
(import stdlib.ssh_agent as agent)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_private_key_format as key_format)
(import stdlib.ssh_key_login as key_login)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  stdlib.ssh_sources.ed25519_login) as ed25519_keys)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.RsaContext r)
  adapter.rsa-enumerate!
  adapter.rsa-sign!
  adapter.rsa-close!
  stdlib.ssh_sources.rsa_login) as rsa_keys)
(import (key_login.login
  stdlib.ssh_agent
  (adapter.Context r)
  adapter.agent-enumerate!
  adapter.agent-sign!
  adapter.agent-close!
  stdlib.ssh_sources.agent_login) as agent_keys)
(import stdlib.str_cat)
(import stdlib.string)

;: Where sources come from and how a login may interact. `home` is empty when
;: no home directory is known; `known-hosts` and `auth-sock` are empty when
;: unset. `passphrase` receives the key's file name and is called only when
;: `interactive`. `unlock-ms` bounds each key unlock and `connect-ms` each
;: connection, from when it starts.
(defstruct Policy
  (home String)
  (known-hosts String)
  (auth-sock String)
  (user String)
  (interactive bool)
  (enroll bool)
  (passphrase (-> String private_key.Passphrase))
  (canceled (-> bool))
  (max-known-hosts-bytes i64)
  (max-key-bytes i64)
  (unlock-ms i64)
  (connect-ms i64))

;: A passphrase callback that never supplies one.
(define (no-passphrase [_name : String]) : private_key.Passphrase
  (Declined))

;: A probe that never cancels.
(define (never) : bool
  false)

;: A policy over `home` that logs in as `user` when the remote names none: no
;: override, no agent, no enrollment, 1 MiB known_hosts and the key format's
;: file cap, 90 s per key unlock (an RSA-8192 import on a slow host) and 30 s
;: per connection.
(define (policy
  [home : (& str)]
  [user : (& str)]
  [interactive : bool]
  [passphrase : (-> String private_key.Passphrase)]) : Policy
  (Policy
    (string.copy home)
    ""
    ""
    (string.copy user)
    interactive
    false
    passphrase
    never
    1048576
    (key_format.default-limits).file
    90000
    30000))

;: The value of an environment variable, or empty when it is unset.
(define (env-or-empty [name : (& str)]) : String
  (match (env.get name)
    [(EnvSomeString value) value]
    [(EnvNoString) ""]))

;: The policy of the current process: HOME (USERPROFILE on Windows),
;: SSH_AUTH_SOCK, and USER (USERNAME on Windows) else `git` as the login user.
(define (from-environment
  [interactive : bool]
  [passphrase : (-> String private_key.Passphrase)]) : Policy
  (let
    [found (env-or-empty (cfg windows "USERNAME" "USER"))]
    [user : String
      (if (string.eq (& found) "")
        "git"
        found)]
    [p
      (policy
        (& (env-or-empty (cfg windows "USERPROFILE" "HOME")))
        (& user)
        interactive
        passphrase)]
    (set! p.auth-sock (env-or-empty "SSH_AUTH_SOCK"))
    p))

;: Which source failed. A key file is named by its default file name.
(defenum Source
  (DefaultKnownHosts)
  (OverrideKnownHosts)
  (KeyFile String))

;: Why a source could not be read.
(defenum SourceFailure
  (NoHome)
  (Missing)
  (Denied)
  (Unreadable)
  (TooLarge))

;: Why a login stopped. No variant carries a path, host or file byte.
(defenum Failure
  (InvalidRemote)
  (SourceFailed Source SourceFailure)
  (NoCredential)
  (AgentUnavailable)
  (KeyLocked String)
  (KeyRejected String credentials.Failure)
  (EnrollRefused)
  (EnrollFailed)
  (DialFailed)
  (LoginRefused ssh.Failure))

;: Stable label of a source.
(define (source-label [s : (& Source)]) : String
  (match s
    [(DefaultKnownHosts) "known_hosts"]
    [(OverrideKnownHosts) "known_hosts override"]
    [(KeyFile name) (string.copy name)]))

;: Stable label of a source failure.
(define (source-failure-label [f : (& SourceFailure)]) : String
  (match f
    [(NoHome) "no home directory"]
    [(Missing) "missing"]
    [(Denied) "permission denied"]
    [(Unreadable) "unreadable"]
    [(TooLarge) "too large"]))

;: Stable, credential-free label for a failure.
(define (failure-label [f : (& Failure)]) : String
  (match f
    [(InvalidRemote) "invalid SSH remote"]
    [(SourceFailed source why)
      (str_cat.str-cat (source-label source) ": " (source-failure-label why))]
    [(NoCredential) "no SSH agent or default key file"]
    [(AgentUnavailable) "SSH agent unavailable"]
    [(KeyLocked name)
      (str_cat.str-cat name ": encrypted key needs an interactive passphrase")]
    [(KeyRejected name why)
      (str_cat.str-cat
        name
        ": "
        (credentials.failure-label (credentials.copy-failure why)))]
    [(EnrollRefused) "host key enrollment not enabled"]
    [(EnrollFailed) "host key enrollment failed"]
    [(DialFailed) "TCP connect failed"]
    [(LoginRefused why) (ssh.failure-label why)]))

;: The file contents, the file is absent, or why it could not be read.
(defenum Read
  (:must-use)
  (ReadOk buf.ByteBuf)
  (ReadMissing)
  (ReadFailed SourceFailure))

;: The source failure of an open or read error.
(define (io-failure [error : (& io.IoError)]) : SourceFailure
  (match error
    [(IoPermissionDenied _) (Denied)]
    [_ (Unreadable)]))

;: Read at most `cap` bytes of `path`; one byte more is TooLarge. Every chunk
;: is wiped once copied, so a secret leaves at most the returned buffer.
(define (read-bounded [path : (& str)] [cap : i64]) : Read
  (match (io.file-open path (OpenRead))
    [(ErrIoFile error)
      (match (& error)
        [(IoNotFound _) (ReadMissing)]
        [_ (ReadFailed (io-failure (& error)))])]
    [(OkIoFile handle)
      (let
        [out (buf.with-capacity (+ cap 1))]
        [failed : bool false]
        [why : SourceFailure (Unreadable)]
        [done : bool false]
        (while (not done)
          (let
            [left (- (+ cap 1) (buf.len (& out)))]
            (match (io.file-read-chunk
              handle
              (if (< left 8192)
                left
                8192))
              [(ErrIoRead error)
                (set! why (io-failure (& error)))
                (set! failed true)
                (set! done true)]
              [(OkIoRead chunk)
                (let
                  [part chunk.bytes]
                  [count (buf.len (& part))]
                  (set! out (buf.append-bytes out (buf.as-bytes (& part))))
                  (random.wipe! (buf.as-mut-bytes (&mut part)))
                  (set!
                    done
                    (or chunk.eof (= count 0) (> (buf.len (& out)) cap))))])))
        (match (io.file-close handle)
          [(ErrIoUnit _) unit]
          [(OkIoUnit) unit])
        (cond
          [failed
            (random.wipe! (buf.as-mut-bytes (&mut out)))
            (ReadFailed why)]
          [(> (buf.len (& out)) cap)
            (random.wipe! (buf.as-mut-bytes (&mut out)))
            (ReadFailed (TooLarge))]
          [else (ReadOk out)]))]))

;: `<home>/.ssh/<name>`.
(define (ssh-path [p : (& Policy)] [name : (& str)]) : String
  (str_cat.str-cat (string.copy (& p.home)) "/.ssh/" (string.copy name)))

;: Which known_hosts source the policy selects.
(define (known-hosts-source [p : (& Policy)]) : Source
  (if (string.eq (& p.known-hosts) "")
    (DefaultKnownHosts)
    (OverrideKnownHosts)))

;: The path of the known_hosts source the policy selects.
(define (known-hosts-path [p : (& Policy)]) : String
  (if (string.eq (& p.known-hosts) "")
    (ssh-path p "known_hosts")
    (string.copy (& p.known-hosts))))

;: The known_hosts bytes, or why they could not be read.
(defenum KnownHosts
  (:must-use)
  (KnownHostsLoaded buf.ByteBuf)
  (KnownHostsFailed Failure))

;: Read the policy's known_hosts source under its size cap. A missing default
;: file, or no home without an override, is an empty source.
(define (known-hosts [p : (& Policy)]) : KnownHosts
  (when
    (and (string.eq (& p.known-hosts) "") (string.eq (& p.home) ""))
    (return (KnownHostsLoaded (buf.new))))
  (match (read-bounded (& (known-hosts-path p)) p.max-known-hosts-bytes)
    [(ReadOk bytes) (KnownHostsLoaded bytes)]
    [(ReadMissing)
      (match (known-hosts-source p)
        [(DefaultKnownHosts) (KnownHostsLoaded (buf.new))]
        [_ (KnownHostsFailed (SourceFailed (OverrideKnownHosts) (Missing)))])]
    [(ReadFailed why)
      (KnownHostsFailed (SourceFailed (known-hosts-source p) why))]))

;: Whether enrollment wrote the host key, or why not.
(defenum Enrollment
  (Enrolled)
  (NotEnrolled Failure))

;: The known_hosts line that admits an Unknown host, or empty for any other
;: failure.
(define (enrollment-line [f : (& Failure)]) : String
  (match f
    [(LoginRefused (HostNotTrusted trust))
      (match (& trust.decision)
        [(Unknown e)
          (str_cat.str-cat
            (string.copy (& e.lookup-token))
            " "
            (string.copy (& e.key-format))
            " "
            (string.copy (& e.key-base64))
            "\n")]
        [_ ""])]
    [_ ""]))

;: Whether a failure is an Unknown host that enrollment could admit.
(define (unknown-host? [f : (& Failure)]) : bool
  (not (string.eq (& (enrollment-line f)) "")))

;: Append the key of the Unknown host that `f` refused to the policy's
;: known_hosts file. Refused unless the policy is interactive and opted into
;: enrollment; nothing but that one line is ever written.
(define (enroll! [p : (& Policy)] [f : (& Failure)]) : Enrollment
  (let
    [line (enrollment-line f)]
    (when (string.eq (& line) "") (return (NotEnrolled (EnrollFailed))))
    (unless (and p.interactive p.enroll) (return (NotEnrolled (EnrollRefused))))
    (when
      (and (string.eq (& p.known-hosts) "") (string.eq (& p.home) ""))
      (return (NotEnrolled (EnrollFailed))))
    (let
      [path (known-hosts-path p)]
      [lead
        (match (read-bounded (& path) p.max-known-hosts-bytes)
          [(ReadOk bytes)
            (let
              [n (buf.len (& bytes))]
              (if (and (> n 0) (!= (buf.ref (& bytes) (- n 1)) (cast 10 : u8)))
                "\n"
                ""))]
          [(ReadMissing) ""]
          [(ReadFailed _) (return (NotEnrolled (EnrollFailed)))])]
      [text (str_cat.str-cat lead line)]
      (when
        (string.eq (& p.known-hosts) "")
        (match (fs.try-mkdir-if-missing (& (ssh-path p "")))
          [(ErrIoUnit _) (return (NotEnrolled (EnrollFailed)))]
          [(OkIoUnit) unit]))
      (match (io.file-open (& path) (OpenWriteAppend))
        [(ErrIoFile _) (NotEnrolled (EnrollFailed))]
        [(OkIoFile handle)
          (let
            [wrote
              (match (io.file-write handle (buf.str-as-bytes (& text)))
                [(OkIoUnit) true]
                [(ErrIoUnit _) false])]
            [closed
              (match (io.file-close handle)
                [(OkIoUnit) true]
                [(ErrIoUnit _) false])]
            (if (and wrote closed)
              (Enrolled)
              (NotEnrolled (EnrollFailed))))]))))

;: One credential to try: an agent endpoint, or a default key file by its
;: `key-name` index.
(defenum Candidate
  (AgentAt ipc.LocalIpcEndpoint)
  (KeyAt i64))

;: The number of default key files.
(define default-key-count : i64
  2)

;: The default key file name at `index`, in the order they are tried.
(define (key-name [index : i64]) : String
  (if (= index 0)
    "id_ed25519"
    "id_rsa"))

;: The credentials to try, in order: the SSH_AUTH_SOCK agent when its value is
;: a valid endpoint, then each default key file that exists.
(define (candidates [p : (& Policy)]) : (__tl_dyn-array Candidate)
  (let
    [out : (__tl_dyn-array Candidate) (__tl_make-array Candidate 0)]
    (match (agent.auth-sock
      (not (string.eq (& p.auth-sock) ""))
      (& p.auth-sock))
      [(Endpoint e) (__tl_array-push! out (AgentAt e))]
      [(EndpointUnset) unit]
      [(EndpointInvalid) unit])
    (unless
      (string.eq (& p.home) "")
      (for [index (iterator.range 0 default-key-count)]
        (when
          (io.file-exists? (ssh-path p (& (key-name index))))
          (__tl_array-push! out (KeyAt index)))))
    out))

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
(define (connect-config [p : (& Policy)]) : ssh.Config
  (ssh.config (+ (ssh.now) p.connect-ms) p.canceled))

;: A socket dialed to the endpoint, or why not.
(defenum Dialed
  (:cleanup close-dialed)
  (:must-use)
  (DialedTo ssh.Socket (:owned))
  (NotDialed Failure))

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

;: Accept the agent peer: SSH_AUTH_SOCK is trusted as given, as OpenSSH does.
(define (any-peer [_peer : ipc.LocalIpcPeer]) : bool
  true)

;: The host's local IPC adapter with no socket owner or mode requirement.
(define (agent-adapter) : ipc.LocalIpcAdapter
  (cfg
    windows
    (ipc_host.adapter)
    (ipc_host.adapter (ipc_host.LocalIpcLinuxPathPolicy -1 -1 0))))

;: Log in through the agent at `address` on a fresh connection.
(define (try-agent
  [address : (& ipc.LocalIpcEndpoint)]
  [resolver : (&mut native.Resolver)]
  [endpoint : (& ssh.Endpoint)]
  [sources : (& (Slice buf.ByteBuf))]
  [p : (& Policy)]) : Attempt
  (let
    [conf (connect-config p)]
    (with
      ([connection
          (ipc.connect
            (agent-adapter)
            address
            any-peer
            conf.deadline
            conf.canceled
            conf.work)
          ipc.cleanup-local-ipc-connection])
      (match (ipc.connection-result (& connection))
        [(Err _) (Next (AgentUnavailable))]
        [(Ok)
          (match (dial resolver endpoint (& conf))
            [(NotDialed why) (Stop why)]
            [(DialedTo s)
              (attempt-of
                (agent_keys.login
                  s
                  endpoint
                  sources
                  (agent.context
                    (&mut connection)
                    (& (credentials.default-limits)))
                  (& conf)))])]))))

;: Unlock key file bytes. A non-interactive policy declines an encrypted key
;: without calling the policy's callback.
(define (unlock-key [p : (& Policy)] [index : i64] [armor : (& bytes)]) : private_key.UnlockResult
  (let
    [attempts (private_key.attempts 1)]
    [deadline (+ (ssh.now) p.unlock-ms)]
    (if p.interactive
      (let
        [ask p.passphrase]
        [prompt
          (lambda () : private_key.Passphrase
            (ask (key-name index)))]
        (private_key.unlock-within
          armor
          prompt
          (&mut attempts)
          deadline
          1000000))
      (private_key.unlock-within
        armor
        private_key.no-passphrase
        (&mut attempts)
        deadline
        1000000))))

;: Log in with default key file `name` on a fresh connection.
(define (try-key
  [index : i64]
  [resolver : (&mut native.Resolver)]
  [endpoint : (& ssh.Endpoint)]
  [sources : (& (Slice buf.ByteBuf))]
  [p : (& Policy)]) : Attempt
  (match (read-bounded (& (ssh-path p (& (key-name index)))) p.max-key-bytes)
    [(ReadMissing) (Next (SourceFailed (KeyFile (key-name index)) (Missing)))]
    [(ReadFailed why) (Next (SourceFailed (KeyFile (key-name index)) why))]
    [(ReadOk armor)
      (let
        [name (key-name index)]
        [unlocked (unlock-key p index (buf.as-bytes (& armor)))]
        (random.wipe! (buf.as-mut-bytes (&mut armor)))
        (try-unlocked (& name) unlocked resolver endpoint sources p))]))

;: Log in with an unlocked key file `name`, or report why it did not unlock.
(define (try-unlocked
  [name : (& str)]
  [unlocked : private_key.UnlockResult]
  [resolver : (&mut native.Resolver)]
  [endpoint : (& ssh.Endpoint)]
  [sources : (& (Slice buf.ByteBuf))]
  [p : (& Policy)]) : Attempt
  (match unlocked
    [(Rejected why)
      (if (match (& why)
        [(Locked) true]
        [_ false])
        (Next (KeyLocked (string.copy name)))
        (Next (KeyRejected (string.copy name) why)))]
    [(Unlocked key)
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
                  sources
                  (private_key.context (&mut owned))
                  (& conf)))])))]
    [(UnlockedRsa key)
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
                  sources
                  (private_key.rsa-context (&mut owned))
                  (& conf)))])))]))

;: An authenticated session, or why the login stopped. A failure has closed
;: every connection it opened.
(defenum Login
  (:cleanup close-login)
  (:must-use)
  (LoggedIn ssh.Session (:owned))
  (LoginFailed Failure))

;: Try one credential.
(define (try-candidate
  [c : (& Candidate)]
  [resolver : (&mut native.Resolver)]
  [endpoint : (& ssh.Endpoint)]
  [sources : (& (Slice buf.ByteBuf))]
  [p : (& Policy)]) : Attempt
  (match c
    [(AgentAt address) (try-agent address resolver endpoint sources p)]
    [(KeyAt index) (try-key index resolver endpoint sources p)]))

;: Log in to the endpoint with the policy's sources. Each credential runs on
;: a fresh connection until one logs in or a failure stops the login; when
;: every credential fails, the last failure is reported. An Unknown host is
;: enrolled only as `enroll!` allows, then the login starts over once.
(define (login [endpoint : (& ssh.Endpoint)] [p : (& Policy)]) : Login
  (let
    [tried (candidates p)]
    (when (= (array-length tried) 0) (return (LoginFailed (NoCredential))))
    (match (native.open-system)
      [(OpenFailed _) (LoginFailed (DialFailed))]
      [(Opened state)
        (let
          [resolver state]
          [enrolled : bool false]
          [last : Failure (NoCredential)]
          (while true
            (let
              [source
                (match (known-hosts p)
                  [(KnownHostsLoaded bytes) bytes]
                  [(KnownHostsFailed why) (return (LoginFailed why))])]
              [sources (array source)]
              [restart : bool false]
              (for [c (& tried)]
                (unless
                  restart
                  (match (try-candidate
                    c
                    (&mut resolver)
                    endpoint
                    (& sources)
                    p)
                    [(Done live) (return (LoggedIn live))]
                    [(Next why) (set! last why)]
                    [(Stop why)
                      (when
                        (or enrolled (not (unknown-host? (& why))))
                        (return (LoginFailed why)))
                      (match (enroll! p (& why))
                        [(Enrolled) unit]
                        [(NotEnrolled (EnrollFailed))
                          (return (LoginFailed (EnrollFailed)))]
                        [(NotEnrolled _) (return (LoginFailed why))])
                      (set! enrolled true)
                      (set! restart true)])))
              (unless restart (return (LoginFailed last)))))
          (LoginFailed last))])))