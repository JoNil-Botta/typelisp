;# Drive the public client over TCP against the disposable sshd from
;# scripts/verify-ssh-openssh-loopback.sh. The client key and the host pin go
;# into a private home's `.ssh`, and `stdlib.ssh_sources` discovers them as a
;# user's `id_ed25519` or `id_rsa` and `known_hosts`. The Ed25519 run first
;# checks that an unpinned host is refused without writing, then enrolls it
;# with the explicit interactive opt-in and must write exactly the pin.
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_client_transport as client)
(import stdlib.ssh_exec as ex)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_session as sess)
(import stdlib.ssh_sources as sources)
(import src.git_ssh_login_core as ssh_login)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.tests.ssh_sources_home as home)

;: Whether the client key at `path` is RSA, from its `.pub` file.
(define (rsa-key? [path : (& str)]) : bool
  (match (io.try-read-file (& (str_cat.str-cat (string.copy path) ".pub")))
    [(OkIoBytes data)
      (string.is-string-prefix-at (& (buf.to-string data)) "ssh-rsa " 0)]
    [_ (io.panic "SSH fixture client public key file unreadable")]))

;: A private home beside the key file holding it under its default name and,
;: unless empty, the pin as known_hosts.
(define (stage-home [key-file : (& str)] [line : (& str)] [suffix : (& str)]) : String
  (let
    [root (str_cat.str-cat (string.copy key-file) (string.copy suffix))]
    [armor
      (match (io.try-read-file key-file)
        [(OkIoBytes data) data]
        [_ (io.panic "SSH fixture client key file unreadable")])]
    (home.put!
      (& root)
      (if (rsa-key? key-file)
        "id_rsa"
        "id_ed25519")
      (buf.as-bytes (& armor)))
    (unless
      (string.eq line "")
      (let
        [pinned (str_cat.str-cat (string.copy line) "\n")]
        (home.put! (& root) "known_hosts" (buf.str-as-bytes (& pinned)))))
    root))

;: A non-interactive policy over `root` that allows `connect-ms` for the key
;: unlock and for each connection. An RSA-3072 import runs 64 constant-time
;: Miller-Rabin rounds on each factor plus a pairwise sign and verify: under
;: 2 s on one uncontended desktop core, so 20 s keeps a 10x margin.
(define (sources-policy [root : (& str)] [connect-ms : i64]) : sources.Policy
  (let
    [p (sources.policy root "git" false sources.no-passphrase)]
    (set! p.unlock-ms connect-ms)
    (set! p.connect-ms connect-ms)
    p))

;: Log in with the sources of `root`; a failure is reported as the client's.
(define (login [identity : (& ssh.Endpoint)] [p : (& sources.Policy)]) : ssh.Connected
  (match (ssh_login.login identity p)
    [(LoggedIn live) (ssh.Connected live)]
    [(LoginFailed why)
      (match why
        [(LoginRefused failure) (ssh.NotConnected failure)]
        [_
          (io.eprintln
            "SSH fixture sources: {}"
            (ssh_login.failure-label (& why)))
          (io.panic "SSH fixture credential sources failed")])]))

;: An unpinned host is refused without writing known_hosts; the interactive
;: opt-in then enrolls exactly the script's pin and logs in.
(define (enroll
  [identity : (& ssh.Endpoint)]
  [line : (& str)]
  [key-file : (& str)]) : ssh.Connected
  (let
    [root (stage-home key-file "" ".enroll")]
    [p (sources-policy (& root) 20000)]
    (match (login identity (& p))
      [(Connected session)
        (ssh.close-session session)
        (io.panic "SSH fixture admitted an unpinned host")]
      [(NotConnected why)
        (unless
          (match (& why)
            [(HostNotTrusted trust)
              (match (& trust.decision)
                [(Unknown _) true]
                [_ false])]
            [_ false])
          (io.eprintln "SSH fixture: {}" (ssh.failure-label (& why)))
          (io.panic "SSH fixture expected an unknown host"))])
    (unless
      (string.eq (& (home.contents (& root) "known_hosts")) "")
      (io.panic "SSH fixture wrote known_hosts without the opt-in"))
    (set! p.interactive true)
    (set! p.enroll true)
    (let
      [connected (login identity (& p))]
      (unless
        (string.eq
          (& (home.contents (& root) "known_hosts"))
          (& (str_cat.str-cat (string.copy line) "\n")))
        (io.eprintln "enrolled: {}" (home.contents (& root) "known_hosts"))
        (io.panic "SSH fixture enrolled a line other than the pin"))
      connected)))

;: Whether the drained stream equals `expected` exactly.
(define (stream-equals!
  [result : (&mut sess.Result)]
  [stream : sess.Stream]
  [expected : (& bytes)]) : bool
  (let
    [scratch (buf.from-array (__tl_make-array u8 64))]
    [offset : i64 0]
    [size (buf.bytes-length expected)]
    (while true
      (let
        [chunk
          (sess.take-prefix! result stream (buf.as-mut-bytes (&mut scratch)))]
        (when (= chunk.count 0) (return (= offset size)))
        (when
          (or
            (> (+ offset chunk.count) size)
            (not
              (ua.same-bytes?
                (buf.bytes-slice-view (buf.as-bytes (& scratch)) 0 chunk.count)
                (buf.bytes-slice-view expected offset chunk.count))))
          (return false))
        (+= offset chunk.count))))
  false)

;: The exec completed, closed in order, exited 23 and wrote the expected streams.
(define (check-result [outcome : ex.Outcome]) : unit
  (match outcome.cause
    [(Clean) unit]
    [(TransportFailed _) (io.panic "SSH exec transport failed")]
    [(MalformedPeer) (io.panic "SSH exec received malformed peer packet")]
    [(SendFailed) (io.panic "SSH exec send failed")])
  (let
    [result outcome.result]
    (unless
      (match (& result.reason)
        [(Complete) true]
        [_ false])
      (io.panic "SSH exec did not complete"))
    (unless
      (and result.flags.accepted result.flags.peer-close)
      (io.panic "SSH exec did not accept and close the channel"))
    (unless
      (match (& result.exit)
        [(Status code) (= code 23)]
        [_ false])
      (io.panic "SSH exec expected remote exit status 23"))
    (unless
      (stream-equals!
        (&mut result)
        (sess.Stdout)
        (buf.str-as-bytes "typelisp stdout\n"))
      (io.panic "SSH exec stdout mismatch"))
    (unless
      (stream-equals!
        (&mut result)
        (sess.Stderr)
        (buf.str-as-bytes "typelisp stderr\n"))
      (io.panic "SSH exec stderr mismatch"))))

;: Run one exec over the session, answering idle waits and key re-exchange
;: steps, and return its outcome.
(define (exec
  [session : ssh.Session]
  [limits : sess.Limits]
  [command : (& bytes)]) : ex.Outcome
  (let
    [s session.socket]
    [exchange session.exchanger]
    (match (ex.start session.connection limits (sess.NoEnv) command (ssh.now))
      [(InvalidConfiguration) (io.panic "SSH exec start refused")]
      [(Started x)
        (while true
          (let
            [step (ex.progress x (ssh.now))]
            (set! x step.exec)
            (match step.event
              [(Idle read write) (ssh.wait! (&mut s) read write)]
              [(NeedKexInit)
                (let
                  [answer (client.init exchange (ex.transport (& x)))]
                  (set! exchange answer.exchanger)
                  (match answer.step
                    [(Init bytes)
                      (unless
                        (ex.kex-init! (&mut x) (buf.as-bytes (& bytes)))
                        (io.panic "SSH exec KEX init refused"))]
                    [_ (io.panic "SSH exec KEX init failed")]))]
              [(NeedKexReply)
                (let
                  [answer (client.reply exchange (ex.transport (& x)))]
                  (set! exchange answer.exchanger)
                  (match answer.step
                    [(Keys keys) (set! x (ex.kex-keys x keys))]
                    [_ (io.panic "SSH exec KEX reply failed")]))]
              [(Finished)
                (client.close-exchanger exchange)
                (match (ex.finish x)
                  [(Done outcome)
                    (ssh.close-socket s)
                    (return outcome)]
                  [_ (io.panic "SSH exec finish refused")])]
              [_ unit])))
        (io.panic "unreachable SSH exec")])))

;: Run the fixture command on the session and check its outcome.
(define (run-exec [session : ssh.Session]) : unit
  (let
    [deadline (+ (ssh.now) 10000)]
    [limits
      (sess.Limits
        4096
        1024
        139264
        139264
        139264
        0
        0
        0
        256
        64
        1024
        65536
        32768
        4096
        5000
        2000
        deadline)]
    [command
      "printf 'typelisp stdout\\n'; printf 'typelisp stderr\\n' >&2; exit 23"]
    (ssh.set-deadline! (&mut session.socket) deadline)
    (check-result (exec session limits (buf.str-as-bytes (& command))))))

;: The trust report of an admitted host must be Trusted.
(define (check-trusted [session : (& ssh.Session)]) : unit
  (match (client.trust-report (& session.exchanger))
    [(KnownHostsReport report)
      (match (& report.decision)
        [(Trusted) unit]
        [_ (io.panic "SSH fixture expected a trusted known_hosts key")])]
    [_ (io.panic "SSH fixture missing known_hosts report")]))

;: Check a wrong pin is refused, or log in and run the exec.
(define (main) : i64
  (unless
    (= (io.arg-count) 7)
    (io.panic
      "SSH fixture expects host, port, user, known_hosts line, key path and mode"))
  (let
    [host (io.arg 1)]
    [port-arg (io.arg 2)]
    [port
      (match (string.parse-i64 (& port-arg))
        [(OkParseI64 port) port]
        [_ (io.panic "invalid SSH fixture port")])]
    [line (io.arg 4)]
    [key-file (io.arg 5)]
    [mode (io.arg 6)]
    [wrong (string.eq (& mode) "wrong-pin")]
    (unless
      (and
        (string.eq (& host) "127.0.0.1")
        (> port 1023)
        (<= port 65535)
        (or wrong (string.eq (& mode) "exec")))
      (io.panic "invalid SSH fixture host, port or mode"))
    (let
      [identity (ssh.Endpoint (io.arg 3) host (parse.KnownHostsHostName) port)]
      (match (if (or wrong (rsa-key? (& key-file)))
        (let
          [root (stage-home (& key-file) (& line) ".home")]
          (login (& identity) (& (sources-policy (& root) 20000))))
        (enroll (& identity) (& line) (& key-file)))
        [(NotConnected why)
          (unless
            (and
              wrong
              (match (& why)
                [(HostNotTrusted trust)
                  (match (& trust.decision)
                    [(Changed) true]
                    [_ false])]
                [_ false]))
            (io.eprintln "SSH fixture: {}" (ssh.failure-label (& why)))
            (io.panic "SSH fixture login failed"))
          0]
        [(Connected session)
          (when wrong (io.panic "SSH fixture accepted the wrong host pin"))
          (check-trusted (& session))
          (run-exec session)
          0]))))