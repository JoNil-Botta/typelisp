;# Fetch refs and a pack from real `git-upload-pack` through the native SSH
;# client and the #7080 adapter, against the disposable sshd started by
;# scripts/verify-ssh-openssh-loopback.sh, and verify every object of the pack.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_x25519 as x25519)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.ssh_auth_policy as auth)
(import stdlib.ssh_client_transport as client)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.ssh_known_hosts_hash as hashed)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_session as sess)
(import stdlib.str_cat)
(import stdlib.string)
(import git_object_core as git)
(import git_pack_core as pack)
(import git_protocol_core as proto)
(import git_ssh_remote_core as remote)
(import git_ssh_transport_core as gs)
(import ssh_openssh_loopback as base)

(define port : i64
  0)
(define line : String
  "")
(define user : String
  "")
(define key-file : String
  "")
(define head : String
  "")
(define listed : String
  "")
(define connections : i64
  0)
(define packed : String
  "")

(define (identity) : parse.KnownHostsIdentity
  (parse.KnownHostsIdentity "127.0.0.1" (parse.KnownHostsHostName) port))

(define (exchanger) : client.Exchanger
  (let
    [sources (array (buf.from-bytes (buf.str-as-bytes (& line))))]
    [policy
      (match (hosts.prepare (& sources) (identity) (& (hashed.default-limits)))
        [(Ready policy) policy]
        [_ (io.panic "invalid Git SSH fixture known_hosts policy")])]
    (client.exchanger
      (identity)
      (client.known-hosts-trust policy)
      x25519.generate)))

;: Pin the host key, authenticate with the fixture key, hand over the
;: connection. `context` points to the stream slot of a live caller frame.
(define (login [context : i64]) : base.Authenticated
  (match (base.handshake (base.start context) (exchanger))
    [(Untrusted) (io.panic "Git SSH fixture rejected the generated host pin")]
    [(Ready transport exchange)
      (base.extend-deadline! 20000)
      (match (client.begin-userauth
        transport
        (auth.Config
          (string.copy (& user))
          (auth.default-order)
          (auth.default-limits)
          base.deadline
          false)
        (base.now))
        [(Authenticating c)
          (base.authenticate-key c exchange (string.copy (& key-file)))]
        [(UserauthFailed why) (base.auth-error why)]
        [(NotReady _) (io.panic "Git SSH fixture transport not ready")])]))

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
      (+ (base.now) 30000))
    4096
    4096))

(define (session) : proto.GitSession
  (let
    [prefixes : (__tl_dyn-array String) (__tl_make-array String 0)]
    (__tl_array-push! prefixes "HEAD")
    (__tl_array-push! prefixes "refs/heads/")
    (proto.git-session-new-ls-refs
      (proto.GitLsRefsOptions prefixes true 65536)
      (proto.GitFetchOptions false true true)
      (proto.git-protocol-default-limits))))

(define (want [refs : (& refs (__tl_dyn-array proto.GitLsRef))]) : unit
  (for [index (iterator.range 0 (array-length refs))]
    (match (& (array-ref refs index))
      [(Ref ref)
        (when
          (string.eq (& ref.name) "refs/heads/main")
          (set! listed (string.copy (& ref.id.hex))))]
      [(Unborn _ _) unit])))

(define (error-name [error : (& error gs.GitSshError)]) : String
  (match error
    [(GitSshOpenRefused _) "open refused"]
    [(GitSshEnvRefused) "env refused"]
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

;: Drive the fetch on the current connection. A refused env request opens a
;: second authenticated connection for the retry.
(define (drive [step : gs.GitSshStep] [exchange : client.Exchanger]) : String
  (match step
    [(GitSshAdvance t)
      (drive (gs.git-ssh-step t (gs.GitSshContinue) (base.now)) exchange)]
    [(GitSshWait _ _ t)
      (base.pause)
      (drive (gs.git-ssh-step t (gs.GitSshContinue) (base.now)) exchange)]
    [(GitSshNeedKexInit t)
      (let
        [answer (client.init exchange (gs.git-ssh-exchange-transport (& t)))]
        (match answer.step
          [(Init bytes)
            (drive
              (gs.git-ssh-step
                (gs.git-ssh-kex-init t (buf.as-bytes (& bytes)))
                (gs.GitSshContinue)
                (base.now))
              answer.exchanger)]
          [_ (io.panic "Git SSH fixture KEX init failed")]))]
    [(GitSshNeedKexReply t)
      (let
        [answer (client.reply exchange (gs.git-ssh-exchange-transport (& t)))]
        (match answer.step
          [(Keys keys)
            (drive
              (gs.git-ssh-step
                (gs.git-ssh-kex-keys t keys)
                (gs.GitSshContinue)
                (base.now))
              answer.exchanger)]
          [_ (io.panic "Git SSH fixture KEX reply failed")]))]
    [(GitSshNeedConnection t)
      (client.close-exchanger exchange)
      (set! connections (+ connections 1))
      (with
        ([stream (base.connect (& (identity))) net.cleanup-tcp-stream])
        (run-on (&mut stream) (Retry t)))]
    [(GitSshPack bytes t)
      (set! packed (str_cat.str-cat (string.copy (& packed)) bytes))
      (drive (gs.git-ssh-step t (gs.GitSshContinue) (base.now)) exchange)]
    [(GitSshProgress _ t)
      (drive (gs.git-ssh-step t (gs.GitSshContinue) (base.now)) exchange)]
    [(GitSshShallow _ t)
      (drive (gs.git-ssh-step t (gs.GitSshContinue) (base.now)) exchange)]
    [(GitSshRefs refs t)
      (want (& refs))
      (drive (gs.git-ssh-step t (gs.GitSshContinue) (base.now)) exchange)]
    [(GitSshNeedWants t)
      (unless
        (string.eq (& listed) (& head))
        (io.panic "Git SSH fixture: refs/heads/main was not listed at HEAD"))
      (let
        [wants : (__tl_dyn-array String) (__tl_make-array String 0)]
        (__tl_array-push! wants (string.copy (& head)))
        (drive (gs.git-ssh-want t wants) exchange))]
    [(GitSshComplete facts)
      (client.close-exchanger exchange)
      (match facts.version
        [(V2) "v2"]
        [_ "v0"])]
    [(GitSshFailed error text)
      (client.close-exchanger exchange)
      (io.eprintln "upload-pack stderr: {}" text)
      (io.panic
        (str_cat.str-cat
          "Git SSH fixture fetch failed: "
          (error-name (& error))))]))

(defenum Pending
  (:cleanup close-pending)
  (Fresh remote.GitSshUploadPackRequest)
  (Retry gs.GitSshTransport (:owned)))

;: Log in on `stream` and run the fetch there. The stream slot of this frame
;: is the transport's I/O context, so the fetch runs inside it.
(define (run-on [stream : (&mut net.TcpStream)] [pending : Pending]) : String
  (let
    [context
      (unsafe
        (cast (ptr->int (ptr-addr-of stream)) : i64))]
    [authenticated (login context)]
    [conn authenticated.conn]
    [exchange authenticated.exchange]
    (match pending
      [(Fresh request)
        (drive
          (gs.git-ssh-start conn request (session) (limits) (base.now))
          exchange)]
      [(Retry t) (drive (gs.git-ssh-connect t conn (base.now)) exchange)])))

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
    (set!
      port
      (match (string.parse-i64 (& (io.arg 2)))
        [(OkParseI64 n) n]
        [_ (io.panic "invalid Git SSH fixture port")]))
    (set! user (io.arg 3))
    (set! line (io.arg 4))
    (set! key-file (io.arg 5))
    (set! head (io.arg 8))
    (unless
      (and (string.eq (& host) "127.0.0.1") (> port 1023) (<= port 65535))
      (io.panic "invalid Git SSH fixture host or port"))
    (let
      [request
        (match (remote.git-ssh-upload-pack-request (& remote-text))
          [(Ok request) request]
          [(Err _) (io.panic "invalid Git SSH fixture remote")])]
      (base.extend-deadline! 20000)
      (let
        [version : String
          (with
            ([stream (base.connect (& (identity))) net.cleanup-tcp-stream])
            (run-on (&mut stream) (Fresh request)))]
        (unless
          (string.eq (& version) (& expect))
          (io.panic (str_cat.str-cat "Git SSH fixture selected " version)))
        (unless
          (=
            connections
            (if (string.eq (& expect) "v2")
              0
              1))
          (io.panic "Git SSH fixture connection count"))
        (verify-pack objects)
        0))))