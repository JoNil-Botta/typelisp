;# Where an SSH login finds its known_hosts source and its credential (#11020).
;# `git_ssh_login_core` logs in with what this module selects, so a caller
;# needs only the endpoint and a `Policy`.
;#
;# known_hosts: the policy's explicit override path replaces
;# `<home>/.ssh/known_hosts`; only one file is read. Reads stop one byte past
;# the size cap. A missing default file is an empty source: the host is then
;# Unknown and refused with its fingerprint. A missing override is an error.
;# A host is never trusted on first use. `enroll!` appends an Unknown host's
;# key only when the policy is interactive and opted into enrollment.
;#
;# Credentials, in order: the agent named by SSH_AUTH_SOCK, trusted as given,
;# then `<home>/.ssh/id_ed25519` and `<home>/.ssh/id_rsa`. `open-candidate`
;# connects the agent or reads and unlocks a key file. An encrypted key asks
;# the policy's passphrase callback only when the policy is interactive;
;# otherwise it fails as KeyLocked with the key's file name and no prompt.
;#
;# Errors name a source kind or a default key file name, never a path, host
;# or file byte. Key file bytes are wiped once unlocked.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.env)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.local_ipc as ipc)
(cfg linux (import stdlib.local_ipc_linux as ipc_host))
(cfg windows (import stdlib.local_ipc_windows as ipc_host))
(import stdlib.ssh_agent as agent)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_private_key_format as key_format)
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

;: Why a source or credential is unusable. No variant carries a path, host
;: or file byte.
(defenum Failure
  (SourceFailed Source SourceFailure)
  (NoCredential)
  (AgentUnavailable)
  (KeyLocked String)
  (KeyRejected String credentials.Failure)
  (EnrollRefused)
  (EnrollFailed))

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
    [(EnrollFailed) "host key enrollment failed"]))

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

;: Append an Unknown host's canonical enrollment fields (`ssh_known_hosts`
;: Enrollment: lookup token, key format and base64 key) to the policy's
;: known_hosts file as one line. Refused unless the policy is interactive and
;: opted into enrollment; nothing but that line is ever written. The `.ssh`
;: directory must already exist.
(define (enroll!
  [p : (& Policy)]
  [lookup-token : (& str)]
  [key-format : (& str)]
  [key-base64 : (& str)]) : Enrollment
  (let
    [line
      (if (or
        (string.eq lookup-token "")
        (string.eq key-format "")
        (string.eq key-base64 ""))
        ""
        (str_cat.str-cat
          (string.copy lookup-token)
          " "
          (string.copy key-format)
          " "
          (string.copy key-base64)
          "\n"))]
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

;: Accept the agent peer: SSH_AUTH_SOCK is trusted as given, as OpenSSH does.
(define (any-peer [_peer : ipc.LocalIpcPeer]) : bool
  true)

;: The host's local IPC adapter with no socket owner or mode requirement.
(define (agent-adapter) : ipc.LocalIpcAdapter
  (cfg
    windows
    (ipc_host.adapter)
    (ipc_host.adapter (ipc_host.LocalIpcLinuxPathPolicy -1 -1 0))))

;: Unlock key file bytes. A non-interactive policy declines an encrypted key
;: without calling the policy's callback.
(define (unlock-key
  [p : (& Policy)]
  [index : i64]
  [armor : (& bytes)]
  [deadline : i64]) : private_key.UnlockResult
  (let
    [attempts (private_key.attempts 1)]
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

;: An opened credential, or why the candidate is unusable.
(defenum Opened
  (:cleanup close-opened)
  (:must-use)
  (AgentOpened ipc.LocalIpcConnection (:owned))
  (KeyOpened private_key.Key (:owned))
  (RsaKeyOpened private_key.RsaKey (:owned))
  (NotOpened Failure))

;: Read and unlock default key file `index` by `deadline`.
(define (open-key [p : (& Policy)] [index : i64] [deadline : i64]) : Opened
  (match (read-bounded (& (ssh-path p (& (key-name index)))) p.max-key-bytes)
    [(ReadMissing)
      (NotOpened (SourceFailed (KeyFile (key-name index)) (Missing)))]
    [(ReadFailed why) (NotOpened (SourceFailed (KeyFile (key-name index)) why))]
    [(ReadOk armor)
      (let
        [unlocked (unlock-key p index (buf.as-bytes (& armor)) deadline)]
        (random.wipe! (buf.as-mut-bytes (&mut armor)))
        (match unlocked
          [(Unlocked key) (KeyOpened key)]
          [(UnlockedRsa key) (RsaKeyOpened key)]
          [(Rejected why)
            (if (match (& why)
              [(Locked) true]
              [_ false])
              (NotOpened (KeyLocked (key-name index)))
              (NotOpened (KeyRejected (key-name index) why)))]))]))

;: Open one candidate at monotonic time `now` in ms: connect the agent within
;: the policy's connection allowance, or unlock the key file within its
;: unlock allowance. Register an agent connection with `ssh_agent.context`.
(define (open-candidate [p : (& Policy)] [c : (& Candidate)] [now : i64]) : Opened
  (match c
    [(AgentAt address)
      (let
        [connection
          (ipc.connect
            (agent-adapter)
            address
            any-peer
            (+ now p.connect-ms)
            p.canceled
            1000000)]
        (match (ipc.connection-result (& connection))
          [(Err _)
            (ipc.cleanup-local-ipc-connection connection)
            (NotOpened (AgentUnavailable))]
          [(Ok) (AgentOpened connection)]))]
    [(KeyAt index) (open-key p index (+ now p.unlock-ms))]))