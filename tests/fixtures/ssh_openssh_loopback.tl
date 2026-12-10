;# Drive the public client over TCP against the disposable sshd from
;# scripts/verify-ssh-openssh-loopback.sh.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.io)
(import stdlib.net.connect)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_linux as native)
(import stdlib.net.resolver_policy as family)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_client_transport as client)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_exec as ex)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_key_login as key_login)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  ssh_openssh_loopback.ed25519_login) as ed25519_keys)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.RsaContext r)
  adapter.rsa-enumerate!
  adapter.rsa-sign!
  adapter.rsa-close!
  ssh_openssh_loopback.rsa_login) as rsa_keys)
(import stdlib.ssh_session as sess)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.string)

;: The fixture's uncancelable probe.
(define (never) : bool
  false)

;: A configuration whose deadline is `ms` from now.
(define (within [ms : i64]) : ssh.Config
  (ssh.config (+ (ssh.now) ms) never))

;: A resolver with an explicit empty configuration; the IP literal bypasses DNS.
(define (open-resolver) : native.Resolver
  (let
    [servers : (Array config.Nameserver 0) (make-array config.Nameserver 0)]
    [suffixes : (Array String 0) (make-array String 0)]
    [hosts (buf.str-as-bytes "")]
    (match (native.open
      (config.from-explicit (& servers) (& suffixes) hosts 1000))
      [(Opened state) state]
      [(OpenFailed _) (io.panic "SSH fixture resolver open failed")])))

;: The clear fixture key must never prompt.
(define (reject-passphrase-prompt) : private_key.Passphrase
  (io.panic "SSH fixture clear client key requested a passphrase"))

;: Wall-clock allowance for unlocking the client key, separate from the
;: connection deadline. An RSA-3072 import runs 64 constant-time Miller-Rabin
;: rounds on each factor plus a pairwise sign and verify before the deadline is
;: checked: about 8 s on one uncontended desktop core and over 20 s on a busy
;: hosted CI runner. 90 s keeps a 10x margin over the uncontended measurement.
(define unlock-ms : i64
  90000)

;: Unlock the fixture's clear Ed25519 or RSA client key file within `unlock-ms`.
(define (client-key [path : (& str)]) : private_key.UnlockResult
  (let
    [conf (within unlock-ms)]
    [attempts (private_key.attempts 0)]
    [armor
      (match (io.try-read-file path)
        [(OkIoBytes data) data]
        [_ (io.panic "SSH fixture client key file unreadable")])]
    [unlock
      (private_key.unlock-within
        (buf.as-bytes (& armor))
        reject-passphrase-prompt
        (&mut attempts)
        conf.deadline
        conf.work)]
    (random.wipe! (buf.as-mut-bytes (&mut armor)))
    unlock))

;: Dial the fixture's validated loopback endpoint.
(define (dial [identity : (& ssh.Endpoint)] [conf : (& ssh.Config)]) : ssh.Socket
  (let
    [state (open-resolver)]
    (match (ssh.connect-port identity)
      [(NoPort) (io.panic "invalid SSH fixture port")]
      [(TcpPort port)
        (match (native.resolve-and-connect!
          (&mut state)
          (& identity.host)
          port
          (connect.Request (family.V6ThenV4) conf.deadline conf.work 16)
          conf.canceled)
          [(Stopped _ _) (io.panic "SSH fixture TCP connect failed")]
          [(Connected stream _) (ssh.socket stream conf)])])))

;: Unlock the fixture's Ed25519 or RSA key, then dial, pin the host and
;: authenticate within `connect-ms` of the unlock finishing.
(define (login
  [identity : (& ssh.Endpoint)]
  [line : (& str)]
  [key-file : (& str)]
  [connect-ms : i64]) : ssh.Connected
  (let
    [sources (array (buf.from-bytes (buf.str-as-bytes line)))]
    [unlocked (client-key key-file)]
    [settings (within connect-ms)]
    [conf (& settings)]
    (match unlocked
      [(Rejected why)
        (io.eprintln
          "SSH fixture key unlock: {}"
          (credentials.failure-label why))
        (io.panic "SSH fixture credential provider failed")]
      [(Unlocked key)
        (with
          ([owned key private_key.close-key])
          (ed25519_keys.login
            (dial identity conf)
            identity
            (& sources)
            (private_key.context (&mut owned))
            conf))]
      [(UnlockedRsa key)
        (with
          ([owned key private_key.close-rsa-key])
          (rsa_keys.login
            (dial identity conf)
            identity
            (& sources)
            (private_key.rsa-context (&mut owned))
            conf))])))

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
      (match (login (& identity) (& line) (& key-file) 20000)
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