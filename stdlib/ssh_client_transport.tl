;# Authenticated client transport: drives ssh_transport's exchange events with
;# ssh_kex_exchange. At NeedKexInit `init` draws one X25519 ephemeral from the
;# caller's source (`x25519.generate` in production) and starts the exchange
;# over the transport's exact transcript; a rekey runs in `(Rekey id)` mode
;# with a copy of the transport's lent session owner. At NeedKexReply `reply`
;# finishes and verifies the exchange; only then does the caller's trust
;# callback see the verified host candidate, once per initial exchange. A
;# rekey asks no trust: its host key must equal the trusted blob byte for
;# byte. `progress` answers both events for a transport the caller still
;# drives, and `begin-userauth` moves an established transport into
;# ssh_userauth_client. After that handoff the same `init` and `reply` answer
;# the userauth and exec layers' exchange events over their borrowed
;# transport. Nothing here parses SSH messages or implements cryptography.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_x25519 as x25519)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_kex_exchange as kex)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_auth_policy as policy)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.io)

;: The caller's host-key trust decision on a post-verification candidate.
(defenum Trust
  (ContextTrust i64 (-> i64 (& c kex.HostCandidate) bool))
  (KnownHostsTrust hosts.Policy))

;: Bind strict host trust to one prepared policy for the requested endpoint.
(define (known-hosts-trust [policy : hosts.Policy]) : Trust
  (KnownHostsTrust policy))

;: Bind a trust callback to its context.
(define (trust [context : i64] [decide : (-> i64 (& c kex.HostCandidate) bool)]) : Trust
  (ContextTrust context decide))

;: Why an exchange step was refused. The caller answers with kex-reject.
(defenum Refusal
  (NotRefused)
  (Exchange kex.KexError)
  (Untrusted)
  (HostChanged)
  (EphemeralFailed)
  (OutOfOrder))

;: The started exchange between NeedKexInit and NeedKexReply.
(defenum Slot
  (:cleanup close-slot)
  (Idle)
  (Waiting kex.Pending (:owned)))

;: The first exchange's known_hosts report, when that policy was used.
(defenum TrustReport
  (NoTrustReport)
  (KnownHostsReport hosts.Report))

;: Exchange driver for one connection. It owns at most one pending exchange,
;: whose ephemeral and transcript copy are wiped when it is dropped.
(defstruct Exchanger
  (:cleanup close-exchanger)
  (slot Slot (:owned) (:opaque))
  (identity parse.KnownHostsIdentity (:opaque))
  (trust Trust (:opaque))
  (ephemeral (-> x25519.KeyResult) (:opaque))
  (refused Refusal (:opaque))
  (trust-report TrustReport (:opaque)))

;: Bind one caller-origin identity to the driver's initial exchange and rekeys.
(define (exchanger
  [identity : parse.KnownHostsIdentity]
  [t : Trust]
  [ephemeral : (-> x25519.KeyResult)]) : Exchanger
  (Exchanger (Idle) identity t ephemeral (NotRefused) (NoTrustReport)))

;: The reason of the latest refused step, or NotRefused.
(define (refusal [x : (& x Exchanger)]) : (& x Refusal)
  (& x.refused))

;: Borrow the initial known_hosts result after acceptance or rejection.
(define (trust-report [x : (& x Exchanger)]) : (& x TrustReport)
  (& x.trust-report))

;: The answer owed to the transport: an init payload for kex-init!, trusted
;: keys for kex-keys, or a refusal for kex-reject.
(defenum Step
  (:cleanup close-step)
  (Init buf.ByteBuf)
  (Keys tr.KexKeys (:owned))
  (Refuse))

;: The driver after one step, and the answer it owes.
(defstruct Answered
  (:cleanup close-answered)
  (exchanger Exchanger (:owned))
  (step Step (:owned)))

;: Record a refusal on an idle driver.
(define (refuse
  [identity : parse.KnownHostsIdentity]
  [t : Trust]
  [ephemeral : (-> x25519.KeyResult)]
  [why : Refusal]
  [report : TrustReport]) : Answered
  (Answered (Exchanger (Idle) identity t ephemeral why report) (Refuse)))

;: Answer NeedKexInit: bind a fresh ephemeral to the transport's transcript
;: and negotiated host algorithm and return KEX_ECDH_INIT.
(define (init [x : Exchanger] [t : (& r tr.Transport)]) : Answered
  (match x.slot
    [(Waiting p)
      (kex.close-pending p)
      (refuse x.identity x.trust x.ephemeral (OutOfOrder) x.trust-report)]
    [(Idle)
      (let
        [mode
          (if (tr.has-session? t)
            (match (kex.carry-session-id (tr.session-id t))
              [(SessionErr e)
                (return
                  (refuse
                    x.identity
                    x.trust
                    x.ephemeral
                    (Exchange e)
                    x.trust-report))]
              [(SessionOk id) (kex.Rekey id)])
            (kex.Initial))]
        [limits : (& r tr.Limits) (tr.configured-limits t)]
        (match (x.ephemeral)
          [(KeyErr _)
            (kex.close-mode mode)
            (refuse
              x.identity
              x.trust
              x.ephemeral
              (EphemeralFailed)
              x.trust-report)]
          [(KeyOk key)
            (match (kex.start
              (& x.identity)
              (tr.host-key t)
              (tr.transcript t)
              key
              mode
              (& limits.wire))
              [(StartErr e)
                (refuse
                  x.identity
                  x.trust
                  x.ephemeral
                  (Exchange e)
                  x.trust-report)]
              [(Started payload pending)
                (Answered
                  (Exchanger
                    (Waiting pending)
                    x.identity
                    x.trust
                    x.ephemeral
                    (NotRefused)
                    x.trust-report)
                  (Init payload))])]))]))

;: Whether the verified host may be trusted: the caller decides on the first
;: exchange; a rekey must present the already trusted blob.
(define (trust-host!
  [x : (&mut Exchanger)]
  [t : (& tr.Transport)]
  [c : (& c kex.HostCandidate)]) : bool
  (if (tr.has-session? t)
    (ua.same-bytes? (kex.candidate-blob c) (tr.host-blob t))
    (match x.trust
      [(KnownHostsTrust policy)
        (let
          [report (hosts.evaluate (& policy) c)]
          [accepted
            (match (& report.decision)
              [(Trusted) true]
              [_ false])]
          (set! x.trust-report (KnownHostsReport report))
          accepted)]
      [(ContextTrust context decide) (decide context c)])))

;: Return a refused step while retaining the idle driver's trust policy.
(define (refuse-idle [idle : Exchanger] [why : Refusal]) : Answered
  (set! idle.refused why)
  (Answered idle (Refuse)))

;: Answer NeedKexReply: decode the transport's exact KEX_ECDH_REPLY, verify
;: it, ask trust, and derive the direction keys only for a trusted host.
(define (reply [x : Exchanger] [t : (& r tr.Transport)]) : Answered
  (match x.slot
    [(Idle) (refuse x.identity x.trust x.ephemeral (OutOfOrder) x.trust-report)]
    [(Waiting p)
      (let
        [payload : (& r bytes) (tr.kex-reply t)]
        [limits : (& r tr.Limits) (tr.configured-limits t)]
        [lim (& limits.wire)]
        [idle
          (Exchanger
            (Idle)
            x.identity
            x.trust
            x.ephemeral
            (NotRefused)
            x.trust-report)]
        (match (codec.decode
          payload
          (& (codec.Context false true false false false))
          lim)
          [(Frame message)
            (match (kex.finish p (& message) payload lim)
              [(VerifyErr e) (refuse-idle idle (Exchange e))]
              [(VerifyOk v)
                (unless
                  (trust-host! (&mut idle) t (kex.candidate (& v)))
                  (kex.close-verified v)
                  (return
                    (refuse-idle
                      idle
                      (if (tr.has-session? t)
                        (HostChanged)
                        (Untrusted)))))
                (let
                  [blob
                    (buf.from-bytes (kex.candidate-blob (kex.candidate (& v))))]
                  (match (kex.accept v)
                    [(AcceptErr e) (refuse-idle idle (Exchange e))]
                    [(AcceptOk est)
                      (Answered
                        idle
                        (Keys
                          (tr.KexKeys
                            est.seal
                            est.open
                            blob
                            (kex.release-session-id est.session))))]))])]
          [_
            (kex.close-pending p)
            (refuse-idle idle (Exchange (kex.UnexpectedMessage)))]))]))

;: Hand one answer to the transport. A refusal poisons it.
(define (answer [t : tr.Transport] [s : Step]) : tr.Transport
  (match s
    [(Init payload)
      (if (tr.kex-init! (&mut t) (buf.as-bytes (& payload)))
        t
        (tr.kex-reject t))]
    [(Keys keys) (tr.kex-keys t keys)]
    [(Refuse) (tr.kex-reject t)]))

;: A transport and its driver after one driving call, and the event.
(defstruct Stepped
  (:cleanup close-stepped)
  (transport tr.Transport (:owned))
  (exchanger Exchanger (:owned))
  (event tr.Event))

;: Progress the transport, answering every exchange event, until it reports
;: anything else. Each event is answered at most once before progressing.
(define (progress [t : tr.Transport] [x : Exchanger]) : Stepped
  (while true
    (let
      [s (tr.progress t)]
      [u s.transport]
      [e s.event]
      (match e
        [(NeedKexInit)
          (let
            [a (init x (& u))]
            (set! x a.exchanger)
            (set! t (answer u a.step)))]
        [(NeedKexReply)
          (let
            [a (reply x (& u))]
            (set! x a.exchanger)
            (set! t (answer u a.step)))]
        [_ (return (Stepped u x e))])))
  (io.panic "unreachable"))

;: Move an established transport into the public-key userauth client, or
;: return it unchanged when it is not established.
(defenum Userauth
  (:cleanup close-userauth)
  (:must-use)
  (Authenticating ua.Client (:owned))
  (NotReady tr.Transport (:owned))
  (UserauthFailed ua.Failure))

;: Take the whole live transport and start userauth over it.
(define (begin-userauth [t : tr.Transport] [config : policy.Config] [now : i64]) : Userauth
  (match (tr.take t)
    [(NotReady back) (NotReady back)]
    [(Handoff session)
      (match (ua.start session config now)
        [(Started c) (Authenticating c)]
        [(StartFailed f) (UserauthFailed f)])]))