;# Drive the public client over TCP against the disposable sshd from
;# scripts/verify-ssh-openssh-loopback.sh.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.crypto_x25519 as x25519)
(import stdlib.io)
(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.net_linux as linux)
(import stdlib.ssh_auth_policy as auth)
(import stdlib.ssh_client_transport as client)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_exec as ex)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.ssh_known_hosts_hash as hashed)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_private_key_format as key_format)
(import stdlib.ssh_session as sess)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.string)
(import stdlib.time)
(import (credentials.backend
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  ssh_openssh_loopback.provider) as provider)

(define deadline : i64
  0)

(define (now) : i64
  (match (time.monotonic-ms)
    [(OkTimeMs milliseconds) milliseconds]
    [_ (io.panic "SSH fixture monotonic clock unavailable")]))

; Fixtures importing this one move the shared deadline through here.
(define (extend-deadline! [milliseconds : i64]) : unit
  (set! deadline (+ (now) milliseconds)))

(define (expired? [_context : i64]) : bool
  (>= (now) deadline))

(define (pause) : unit
  (match (time.sleep-ms 2)
    [(OkTimeUnit) unit]
    [_ (io.panic "SSH fixture wait failed")]))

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

; The context points to a live, exclusively lent reference slot. Callbacks
; run synchronously, and no transport owner leaves the scope of that slot.
(define (read-stream [context : i64] [output : (&mut out bytes)]) : tr.Io
  (unsafe
    (io-step
      (net.tcp-stream-try-read!
        (ptr-read
          (int->ptr
            (cast context : u64)
            : (Ptr (&mut socket-life net.TcpStream))))
        output
        0
        (buf.bytes-mut-length output)))))

(define (write-stream [context : i64] [input : (& in bytes)]) : tr.Io
  (unsafe
    (io-step
      (net.tcp-stream-try-write!
        (ptr-read
          (int->ptr
            (cast context : u64)
            : (Ptr (&mut socket-life net.TcpStream))))
        input
        0
        (buf.bytes-length input)))))

(define (close-stream [context : i64]) : unit
  (match (unsafe
    (net.tcp-stream-close!
      (ptr-read
        (int->ptr (cast context : u64) : (Ptr (&mut socket-life net.TcpStream))))))
    [(Ok) unit]
    [_ (io.panic "SSH fixture socket close failed")]))

(define (connect [identity : (& parse.KnownHostsIdentity)]) : net.TcpStream
  (let
    [ipv4
      (match (ip.parse-ipv4 (& identity.host))
        [(Ipv4Ok address) address]
        [_ (io.panic "invalid SSH fixture IPv4 address")])]
    [address (net.V4 (net.SocketAddrV4 ipv4 identity.port))]
    [limits (net.NetLimits (net.Deadline deadline) net.never-canceled 1024)]
    (match (net.tcp-stream-connect (linux.adapter) address limits)
      [(StreamOk stream) stream]
      [(StreamError why)
        (io.eprintln "SSH fixture TCP connect failed (status {})" why.code)
        (io.panic "SSH fixture connect")])))

(define (start [context : i64]) : tr.Transport
  (match (tr.start
    (tr.duplex context read-stream write-stream close-stream expired?)
    random.fill-random!
    (tr.default-limits))
    [(Started transport) transport]
    [(InvalidStart) (io.panic "SSH transport start refused")]))

(define (transport-error [why : tr.Failure]) : never
  (io.panic
    (match why
      [(ProtocolViolation) "SSH transport protocol violation"]
      [(AuthenticationFailed) "SSH packet authentication failed"]
      [(HardLimit) "SSH transport hard limit"]
      [(Truncated) "SSH transport truncated"]
      [(StreamError code)
        (io.eprintln "SSH stream status {}" code)
        "SSH stream error"]
      [(AdapterFault) "SSH duplex adapter fault"]
      [(Canceled) "SSH transport deadline"]
      [(RandomFailure) "SSH transport randomness failed"]
      [(QueueOverflow) "SSH transport queue overflow"]
      [(KeysRejected) "SSH transport rejected KEX"]
      [(PeerDisconnected code)
        (io.eprintln "SSH peer disconnect code {}" code)
        "SSH peer disconnected"])))

(defenum Handshake
  (:cleanup close-handshake)
  (Ready tr.Transport (:owned) client.Exchanger (:owned))
  (Untrusted))

(define (handshake [transport : tr.Transport] [exchange : client.Exchanger]) : Handshake
  (while true
    (let
      [step (client.progress transport exchange)]
      (set! transport step.transport)
      (set! exchange step.exchanger)
      (match step.event
        [(Established) (return (Ready transport exchange))]
        [(Idle _ _) (pause)]
        [(Failed why)
          (match (client.refusal (& exchange))
            [(Untrusted)
              (match (client.trust-report (& exchange))
                [(KnownHostsReport report)
                  (match (& report.decision)
                    [(Changed) unit]
                    [_
                      (io.panic
                        "SSH fixture expected a changed known_hosts key")])]
                [_ (io.panic "SSH fixture missing known_hosts report")])
              (client.close-exchanger exchange)
              (tr.close transport)
              (return (Untrusted))]
            [_ (transport-error why)])]
        [_ unit])))
  (io.panic "unreachable SSH handshake"))

(define (auth-event! [event : ua.Event]) : unit
  (match event
    [(Busy) unit]
    [(Failed why) (auth-error why)]
    [_ (io.panic "unexpected SSH userauth event after provider call")]))

(define (auth-error [why : ua.Failure]) : never
  (match why
    [(TransportFailed cause) (transport-error cause)]
    [(AuthFailed (Timeout)) (io.panic "SSH userauth deadline")]
    [(AuthFailed (AllCandidatesRefused))
      (io.panic "sshd refused the fixture identity")]
    [(AuthFailed (NoCompatibleAlgorithm))
      (io.panic "SSH userauth has no compatible algorithm")]
    [(AuthFailed (ProviderFailed _)) (io.panic "SSH userauth provider failed")]
    [(AuthFailed _) (io.panic "SSH userauth policy failed")]
    [(NotEstablished) (io.panic "SSH userauth transport was not established")]
    [(EncodeFailed) (io.panic "SSH userauth encoding failed")]
    [(SendRefused) (io.panic "SSH userauth send refused")]))

(define (sign!
  [c : (&mut ua.Client)]
  [request : ua.SignRequest]
  [key : (&mut (provider.Provider key-life))]
  [control : (&mut (credentials.CallControl cancel-life))]) : unit
  (let
    [token
      (match (ua.sign-token (& request) (provider.identity-view key))
        [(SignWith token) token]
        [(UnknownIdentity) (io.panic "SSH sign request for unknown identity")])]
    [result
      (provider.sign!
        key
        token
        (ua.sign-algorithm (& request))
        (ua.preimage (& request))
        control)]
    (auth-event! (ua.signed! c request result (now)))))

(defstruct Authenticated
  (:cleanup close-authenticated)
  (conn ua.Connection (:owned))
  (exchange client.Exchanger (:owned)))

(define (authenticate
  [c : ua.Client]
  [exchange : client.Exchanger]
  [key : (&mut (provider.Provider key-life))]
  [control : (&mut (credentials.CallControl cancel-life))]) : Authenticated
  (while true
    (let
      [step (ua.progress c (now))]
      (set! c step.client)
      (match step.event
        [(Idle _ _) (pause)]
        [(NeedKexInit)
          (let
            [answer (client.init exchange (ua.transport (& c)))]
            (set! exchange answer.exchanger)
            (match answer.step
              [(Init bytes)
                (unless
                  (ua.kex-init! (&mut c) (buf.as-bytes (& bytes)))
                  (io.panic "SSH userauth KEX init refused"))]
              [_ (io.panic "SSH userauth KEX init failed")]))]
        [(NeedKexReply)
          (let
            [answer (client.reply exchange (ua.transport (& c)))]
            (set! exchange answer.exchanger)
            (match answer.step
              [(Keys keys) (set! c (ua.kex-keys c keys))]
              [_ (io.panic "SSH userauth KEX reply failed")]))]
        [(Enumerate)
          (match (provider.enumerate! key control)
            [(Done)
              (auth-event!
                (ua.identities! (&mut c) (provider.identity-view key) (now)))]
            [(Failed why)
              (auth-event! (ua.enumeration-failed! (&mut c) why (now)))])]
        [(Sign request) (sign! (&mut c) request key control)]
        [(Authenticated)
          (match (ua.connect c)
            [(Connected conn) (return (Authenticated conn exchange))]
            [_ (io.panic "SSH authenticated connection handoff failed")])]
        [(Failed why) (auth-error why)]
        [_ unit])))
  (io.panic "unreachable SSH userauth"))

(define (credential-error [why : credentials.Failure]) : never
  (io.eprintln
    "SSH fixture credential status {}"
    (credentials.failure-label why))
  (io.panic "SSH fixture credential provider failed"))

(define (reject-passphrase-prompt) : private_key.Passphrase
  (io.panic "SSH fixture clear client key requested a passphrase"))

(define (authenticate-key
  [c : ua.Client]
  [exchange : client.Exchanger]
  [path : String]) : Authenticated
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) deadline 1000000)]
    [attempts (private_key.attempts 0)]
    [armor
      (match (io.try-read-file (& path))
        [(OkIoBytes data) data]
        [_ (io.panic "SSH fixture client key file unreadable")])]
    [unlock
      (private_key.unlock
        (buf.as-bytes (& armor))
        (& (key_format.default-limits))
        reject-passphrase-prompt
        (&mut control)
        (&mut attempts))]
    (random.wipe! (buf.as-mut-bytes (&mut armor)))
    (match unlock
      [(Rejected why) (credential-error why)]
      [(Unlocked key)
        (with
          ([owned key private_key.close-key])
          (match (provider.open
            (private_key.context (&mut owned))
            (credentials.default-limits))
            [(OpenFailed why) (credential-error why)]
            [(Opened live)
              (with
                ([active live provider.release-provider])
                (let
                  [authenticated
                    (authenticate c exchange (&mut active) (&mut control))]
                  (match (provider.close! (&mut active))
                    [(Done) authenticated]
                    [(Failed why) (credential-error why)])))]))])))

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

(define (check-result [outcome : ex.Outcome]) : unit
  (match outcome.cause
    [(Clean) unit]
    [(TransportFailed why) (transport-error why)]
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

(define (exec [x : ex.Exec] [exchange : client.Exchanger]) : unit
  (while true
    (let
      [step (ex.progress x (now))]
      (set! x step.exec)
      (match step.event
        [(Idle _ _) (pause)]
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
            [(Done result)
              (check-result result)
              (return unit)]
            [_ (io.panic "SSH exec finish refused")])]
        [_ unit])))
  (io.panic "unreachable SSH exec"))

(define (run-exec [authenticated : Authenticated]) : unit
  (let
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
    (match (ex.start
      authenticated.conn
      limits
      (sess.NoEnv)
      (buf.str-as-bytes (& command))
      (now))
      [(Started started) (exec started authenticated.exchange)]
      [(InvalidConfiguration) (io.panic "SSH exec start refused")])))

(define (run
  [stream : (&mut net.TcpStream)]
  [user : String]
  [key-file : String]
  [wrong : bool]
  [exchange : client.Exchanger]) : i64
  (let
    [context
      (unsafe
        (cast (ptr->int (ptr-addr-of stream)) : i64))]
    (run-client context user key-file wrong exchange)))

(define (run-client
  [context : i64]
  [user : String]
  [key-file : String]
  [wrong : bool]
  [initial : client.Exchanger]) : i64
  (match (handshake (start context) initial)
    [(Untrusted)
      (if wrong
        0
        (io.panic "SSH fixture rejected the generated host pin"))]
    [(Ready transport exchange)
      (when wrong (io.panic "SSH fixture accepted the wrong host pin"))
      (match (client.trust-report (& exchange))
        [(KnownHostsReport report)
          (match (& report.decision)
            [(Trusted) unit]
            [_ (io.panic "SSH fixture expected a trusted known_hosts key")])]
        [_ (io.panic "SSH fixture missing known_hosts report")])
      (set! deadline (+ (now) 10000))
      (let
        [config
          (auth.Config
            user
            (auth.default-order)
            (auth.default-limits)
            deadline
            false)]
        (match (client.begin-userauth transport config (now))
          [(Authenticating c)
            (let
              [authenticated (authenticate-key c exchange key-file)]
              (set! deadline (+ (now) 10000))
              (run-exec authenticated)
              0)]
          [(UserauthFailed why) (auth-error why)]
          [(NotReady _)
            (io.panic "SSH fixture transport not ready for authentication")]))]))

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
      [identity (parse.KnownHostsIdentity host (parse.KnownHostsHostName) port)]
      [sources (array (buf.from-bytes (buf.str-as-bytes (& line))))]
      [policy
        (match (hosts.prepare
          (& sources)
          (parse.KnownHostsIdentity
            (string.copy (& identity.host))
            identity.kind
            port)
          (& (hashed.default-limits)))
          [(Ready policy) policy]
          [_ (io.panic "invalid SSH fixture known_hosts policy")])]
      (set! deadline (+ (now) 10000))
      (with
        ([stream (connect (& identity)) net.cleanup-tcp-stream])
        (run
          (&mut stream)
          (io.arg 3)
          (io.arg 5)
          wrong
          (client.exchanger
            identity
            (client.known-hosts-trust policy)
            x25519.generate))))))