;# Fetch refs and a pack from real `git-upload-pack` through the native SSH
;# client and the #7080 adapter, against the disposable sshd started by
;# scripts/verify-ssh-openssh-loopback.sh, and verify every object of the pack.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net.connect)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as family)
(import stdlib.net.resolver_linux as native)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_key_login as keys)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_session as sess)
(import stdlib.str_cat)
(import stdlib.string)
(import git_object_core as git)
(import git_pack_core as pack)
(import git_protocol_core as proto)
(import git_ssh_remote_core as remote)
(import git_ssh_transport_core as gs)

;: The expected refs/heads/main commit.
(define head : String
  "")

;: The listed refs/heads/main commit.
(define listed : String
  "")

;: The received pack bytes.
(define packed : String
  "")

;: The fixture's uncancelable probe.
(define (never) : bool
  false)

;: A resolver with an explicit empty configuration; the IP literal bypasses DNS.
(define (open-resolver) : native.Resolver
  (let
    [servers : (Array config.Nameserver 0) (make-array config.Nameserver 0)]
    [suffixes : (Array String 0) (make-array String 0)]
    [hosts (buf.str-as-bytes "")]
    (match (native.open
      (config.from-explicit (& servers) (& suffixes) hosts 1000))
      [(Opened state) state]
      [(OpenFailed _) (io.panic "Git SSH fixture resolver open failed")])))

;: The clear fixture key must never prompt.
(define (reject-passphrase-prompt) : private_key.Passphrase
  (io.panic "Git SSH fixture clear client key requested a passphrase"))

;: Unlock the fixture's clear client key file.
(define (client-key [path : (& str)] [conf : (& ssh.Config)]) : private_key.Key
  (let
    [attempts (private_key.attempts 0)]
    [armor
      (match (io.try-read-file path)
        [(OkIoBytes data) data]
        [_ (io.panic "Git SSH fixture client key file unreadable")])]
    [unlock
      (keys.unlock-key
        (buf.as-bytes (& armor))
        reject-passphrase-prompt
        (&mut attempts)
        conf)]
    (random.wipe! (buf.as-mut-bytes (&mut armor)))
    (match unlock
      [(Unlocked key) key]
      [(UnlockedRsa other)
        (private_key.close-rsa-key other)
        (io.panic "Git SSH fixture expects an Ed25519 key")]
      [(Rejected _) (io.panic "Git SSH fixture client key rejected")])))

;: Fetch limits under a 30 s deadline.
(define (limits) : gs.GitSshLimits
  (gs.GitSshLimits
    (sess.Limits
      65536
      16384
      262144
      262144
      262144
      0
      0
      0
      65536
      16384
      32768
      1073741824
      1000000
      4096
      10000
      2000
      (+ (ssh.now) 30000))
    4096
    4096))

;: An ls-refs session for HEAD and refs/heads/.
(define (session) : proto.GitSession
  (let
    [prefixes : (__tl_dyn-array String) (__tl_make-array String 0)]
    (__tl_array-push! prefixes "HEAD")
    (__tl_array-push! prefixes "refs/heads/")
    (proto.git-session-new-ls-refs
      (proto.GitLsRefsOptions prefixes true 65536)
      (proto.GitFetchOptions false true true)
      (proto.git-protocol-default-limits))))

;: Record the listed refs/heads/main commit.
(define (want [refs : (& refs (__tl_dyn-array proto.GitLsRef))]) : unit
  (for [index (iterator.range 0 (array-length refs))]
    (match (& (array-ref refs index))
      [(Ref ref)
        (when
          (string.eq (& ref.name) "refs/heads/main")
          (set! listed (string.copy (& ref.id.hex))))]
      [(Unborn _ _) unit])))

;: A stable name for a fetch failure.
(define (error-name [error : (& error gs.GitSshError)]) : String
  (match error
    [(GitSshOpenRefused _) "open refused"]
    [(GitSshExecRefused) "exec refused"]
    [(GitSshChannelProtocol) "channel protocol"]
    [(GitSshDisconnected) "disconnected"]
    [(GitSshTimedOut) "timed out"]
    [(GitSshCancelled) "cancelled"]
    [(GitSshResourceLimit) "resource limit"]
    [(GitSshMalformedAdvertisement _) "malformed advertisement"]
    [(GitSshProtocol _) "Git protocol"]
    [(GitSshRemoteFailed _) "remote failed"]
    [(GitSshExitStatus code)
      (io.eprintln "upload-pack exit status {}" code)
      "exit status"]
    [(GitSshExitSignal _) "exit signal"]
    [(GitSshMissingExitStatus) "missing exit status"]
    [_ "start"]))

;: Answer the caller steps of the fetch until it ends; the selected version.
(define (drive [pumped : gs.GitSshPumped]) : String
  (let
    [link pumped.link]
    (match pumped.step
      [(GitSshPack bytes t)
        (set! packed (str_cat.str-cat (string.copy (& packed)) bytes))
        (drive
          (gs.git-ssh-pump
            link
            (gs.git-ssh-step t (gs.GitSshContinue) (ssh.now))))]
      [(GitSshProgress _ t)
        (drive
          (gs.git-ssh-pump
            link
            (gs.git-ssh-step t (gs.GitSshContinue) (ssh.now))))]
      [(GitSshShallow _ t)
        (drive
          (gs.git-ssh-pump
            link
            (gs.git-ssh-step t (gs.GitSshContinue) (ssh.now))))]
      [(GitSshRefs refs t)
        (want (& refs))
        (drive
          (gs.git-ssh-pump
            link
            (gs.git-ssh-step t (gs.GitSshContinue) (ssh.now))))]
      [(GitSshNeedWants t)
        (unless
          (string.eq (& listed) (& head))
          (io.panic "Git SSH fixture: refs/heads/main was not listed at HEAD"))
        (let
          [wants : (__tl_dyn-array String) (__tl_make-array String 0)]
          (__tl_array-push! wants (string.copy (& head)))
          (drive (gs.git-ssh-pump link (gs.git-ssh-want t wants))))]
      [(GitSshComplete facts)
        (gs.git-ssh-close-link link)
        (match facts.version
          [(V2) "v2"]
          [_ "v0"])]
      [(GitSshFailed error text)
        (gs.git-ssh-close-link link)
        (io.eprintln "upload-pack stderr: {}" text)
        (io.panic
          (str_cat.str-cat
            "Git SSH fixture fetch failed: "
            (error-name (& error))))]
      [(GitSshAdvance t) (drive (gs.git-ssh-pump link (gs.GitSshAdvance t)))]
      [(GitSshWait readable blocked t)
        (drive (gs.git-ssh-pump link (gs.GitSshWait readable blocked t)))]
      [(GitSshNeedKexInit t)
        (drive (gs.git-ssh-pump link (gs.GitSshNeedKexInit t)))]
      [(GitSshNeedKexReply t)
        (drive (gs.git-ssh-pump link (gs.GitSshNeedKexReply t)))])))

;: Dispatch the remote through ssh_client and run the fetch on its one connection.
(define (run
  [request : remote.GitSshUploadPackRequest]
  [line : (& str)]
  [key-file : (& str)]) : String
  (let
    [conf (ssh.config (+ (ssh.now) 20000) never)]
    [state (open-resolver)]
    [sources (array (buf.from-bytes (buf.str-as-bytes line)))]
    (with
      ([key (client-key key-file (& conf)) private_key.close-key])
      (match (native.resolve-and-connect!
        (&mut state)
        (& request.remote.endpoint.host)
        (cast request.remote.endpoint.port : u16)
        (connect.Request (family.V6ThenV4) conf.deadline conf.work 16)
        never)
        [(Stopped _ _) (io.panic "Git SSH fixture TCP connect failed")]
        [(Connected stream _)
          (match (gs.git-ssh-remote-start
            (ssh.socket stream (& conf))
            request
            "git"
            (& sources)
            (&mut key)
            (& conf)
            (session)
            (limits))
            [(GitSshRemoteRefused why)
              (io.eprintln "Git SSH fixture: {}" (ssh.failure-label (& why)))
              (io.panic "Git SSH fixture login failed")]
            [(GitSshRemoteStarted pumped) (drive pumped)])]))))

;: The pack reader's uncancelable probe.
(define (keep-going) : bool
  true)

;: Index and hash every object of the pack; the fetched commit must be in it.
(define (verify-pack [objects : i64]) : unit
  (match (pack.new (git.Sha1) (pack.default-limits))
    [(Err _) (io.panic "Git SSH fixture pack reader")]
    [(Ok reader)
      (let
        [step
          (pack.feed-exact!
            (&mut reader)
            (buf.str-as-bytes (& packed))
            keep-going)]
        (unless
          (match (& step.progress)
            [(PackEnd) true]
            [_ false])
          (io.panic "Git SSH fixture pack did not end"))
        (match (pack.finish
          reader
          (& (make-array git.GitObjectRecord 0))
          keep-going)
          [(Err _) (io.panic "Git SSH fixture pack verification failed")]
          [(Ok store)
            (unless
              (= (pack.object-count (& store)) objects)
              (io.eprintln "pack objects {}" (pack.object-count (& store)))
              (io.panic "Git SSH fixture pack object count"))
            (match (git.git-object-id-from-hex (git.Sha1) (& head))
              [(Ok id)
                (match (pack.lookup-id (& store) (& id))
                  [(Found record)
                    (match (& record.kind)
                      [(Commit) unit]
                      [_ (io.panic "Git SSH fixture head is not a commit")])]
                  [(Missing)
                    (io.panic "Git SSH fixture head missing from pack")])]
              [_ (io.panic "Git SSH fixture head id")])]))]))

;: Fetch over one session and verify the pack.
(define (main) : i64
  (unless
    (= (io.arg-count) 10)
    (io.panic
      "Git SSH fixture expects host, port, user, known_hosts line, key path, remote, version, head and object count"))
  (let
    [host (io.arg 1)]
    [expect (io.arg 7)]
    [remote-text (io.arg 6)]
    [objects
      (match (string.parse-i64 (& (io.arg 9)))
        [(OkParseI64 n) n]
        [_ (io.panic "invalid Git SSH fixture object count")])]
    [port
      (match (string.parse-i64 (& (io.arg 2)))
        [(OkParseI64 n) n]
        [_ (io.panic "invalid Git SSH fixture port")])]
    [user (io.arg 3)]
    [line (io.arg 4)]
    [key-file (io.arg 5)]
    (set! head (io.arg 8))
    (unless
      (and (string.eq (& host) "127.0.0.1") (> port 1023) (<= port 65535))
      (io.panic "invalid Git SSH fixture host or port"))
    (let
      [request
        (match (remote.git-ssh-upload-pack-request (& remote-text))
          [(Ok request) request]
          [(Err _) (io.panic "invalid Git SSH fixture remote")])]
      (unless
        (and
          request.remote.endpoint.has-user
          (string.eq (& request.remote.endpoint.user) (& user))
          (string.eq (& request.remote.endpoint.host) (& host))
          (= request.remote.endpoint.port port))
        (io.panic "Git SSH fixture remote does not name the daemon"))
      (let
        [version : String (run request (& line) (& key-file))]
        (unless
          (string.eq (& version) (& expect))
          (io.panic (str_cat.str-cat "Git SSH fixture selected " version)))
        (verify-pack objects)
        0))))