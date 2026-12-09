;# Client public-key userauth over a handed-off transport session (RFC 4252,
;# 8308 and 8332). ssh_auth_policy decides every request; this adapter encodes
;# them, feeds decoded replies back, and reports what it cannot do itself as
;# events: transport exchange steps, one provider enumeration, and signatures.
;# A signature covers string(first session ID) || the TRUE request prefix,
;# encoded once and retained; the sent request appends only the signature.
;# USERAUTH_SUCCESS is consumed alone: every later packet and unread byte stays
;# in the transport moved into the authenticated connection.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.crypto_random as random)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_userauth as auth)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_extensions as ext)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_auth_policy as policy)
(import stdlib.ssh_credentials as credentials)

;: Terminal causes. Policy outcomes keep their stable redacted category.
(defenum Failure
  (AuthFailed policy.AuthError)
  (TransportFailed tr.Failure)
  (NotEstablished)
  (EncodeFailed)
  (SendRefused))

;: One signing call for the provider. The preimage is owned, so the provider
;: borrows nothing of the transport. Dropping the request wipes it.
(defstruct SignRequest
  (:cleanup close-sign-request)
  (attempt i64 (:opaque))
  (position i64 (:opaque))
  (key buf.ByteBuf (:opaque))
  (algorithm credentials.SignatureAlgorithm (:opaque))
  (preimage buf.ByteBuf (:opaque) (:cleanup wipe-buffer)))

;: Result of one call. Idle and Busy mirror the transport. NeedKexInit and
;: NeedKexReply owe the exchange step through kex-init!, kex-keys or
;: kex-reject. Enumerate owes identities! or enumeration-failed!, Sign owes
;: signed!. Authenticated is answered with connect.
(defenum Event
  (:cleanup close-event)
  (Idle bool bool)
  (Busy)
  (NeedKexInit)
  (NeedKexReply)
  (Enumerate)
  (Sign SignRequest (:owned))
  (Banner String String)
  (Authenticated)
  (Failed Failure))

;: Whether authentication is still running, succeeded, or stopped on a failure.
(defenum Phase
  (Running)
  (Done)
  (Stopped))

;: Retained request bytes, wiped when replaced or dropped.
(defstruct Scratch
  (:cleanup close-scratch)
  (data buf.ByteBuf (:cleanup wipe-buffer)))

;: Userauth in progress. Move-only; dropping it closes the transport.
(defstruct Client
  (:cleanup close)
  (transport tr.Transport (:owned) (:opaque))
  (machine policy.State (:opaque))
  (limits wire.SshWireLimits (:opaque))
  (identities i64 (:opaque))
  (prefix Scratch (:owned) (:opaque))
  (signature Scratch (:owned) (:opaque))
  (sign-attempt i64 (:opaque))
  (sign-algorithm policy.Algorithm (:opaque))
  (sign-width i64 (:opaque))
  (generation i64 (:opaque))
  (requested bool (:opaque))
  (user String (:opaque))
  (proof-algorithm policy.Algorithm (:opaque))
  (proof-extensions policy.Extensions (:opaque))
  (phase Phase (:opaque))
  (failure Failure (:opaque)))

;: The authenticated ssh-connection service: the live transport with its
;: queued successor packets and unread input, for the connection layer only.
(defstruct Connection
  (:cleanup close-connection)
  (transport tr.Transport (:owned) (:opaque))
  (user String (:opaque))
  (algorithm policy.Algorithm (:opaque))
  (extensions policy.Extensions (:opaque)))

;: Construction result. A refused session is closed once.
(defenum Start
  (:cleanup close-start)
  (:must-use)
  (Started Client (:owned))
  (StartFailed Failure))

;: The authenticated connection, or the client when not yet authenticated.
(defenum Connect
  (:cleanup close-connect)
  (:must-use)
  (Connected Connection (:owned))
  (NotAuthenticated Client (:owned)))

;: A client moved through one call, and the event it reported.
(defstruct Stepped
  (:cleanup close-stepped)
  (client Client (:owned))
  (event Event (:owned)))

;: An internal transition: nothing for the caller, or one event.
(defenum Reply
  (:cleanup close-reply)
  (Quiet)
  (Report Event (:owned)))

;: Cleanup for a retained buffer: wipe its bytes before release.
(define (wipe-buffer [b : buf.ByteBuf]) : unit
  (random.wipe! (buf.as-mut-bytes (&mut b))))

;: Wipe the retained bytes and empty the slot.
(define (wipe! [b : (&mut Scratch)]) : unit
  (random.wipe! (buf.as-mut-bytes (&mut b.data)))
  (set! b.data.len 0))

;: Replace retained bytes, wiping the old ones first.
(define (retain! [slot : (&mut Scratch)] [data : buf.ByteBuf]) : unit
  (wipe! slot)
  (set! slot.data data))

;: The provider token for a request, from the snapshot given to identities!.
(defenum Token
  (SignWith credentials.IdentityToken)
  (UnknownIdentity))

;: Resolve the request's identity in the enumerated snapshot. Its public blob
;: must be the one the request was encoded with.
(define (sign-token
  [r : (& SignRequest)]
  [keys : (& (Slice credentials.Identity))]) : Token
  (unless
    (and (>= r.position 0) (< r.position (length keys)))
    (return (UnknownIdentity)))
  (if (same-bytes?
    (credentials.identity-public-blob (& (array-ref keys r.position)))
    (buf.as-bytes (& r.key)))
    (SignWith (credentials.identity-token (& (array-ref keys r.position))))
    (UnknownIdentity)))

;: Whether two byte views have the same length and contents.
(define (same-bytes? [a : (& bytes)] [b : (& bytes)]) : bool
  (and
    (= (buf.bytes-length a) (buf.bytes-length b))
    (all? [i (iterator.range 0 (buf.bytes-length a))]
      (= (buf.bytes-ref a i) (buf.bytes-ref b i)))))

;: The exact signing algorithm the request needs.
(define (sign-algorithm [r : (& SignRequest)]) : credentials.SignatureAlgorithm
  (credentials.copy-algorithm (& r.algorithm)))

;: The exact bytes to sign: string(first session ID) || TRUE request prefix.
(define (preimage [r : (& SignRequest)]) : (& bytes)
  (buf.as-bytes (& r.preimage)))

;: Project the transport's live extension generation onto the policy.
(define (projection [s : (& ext.Snapshot)]) : policy.Extensions
  (policy.Extensions
    (cast s.generation : u64)
    (if s.present
      (policy.Advertised s.ed25519 s.rsa-sha2-512 s.rsa-sha2-256)
      (policy.Unadvertised))))

;: The policy's provider error for a credential provider failure.
(define (provider-error [why : (& credentials.Failure)]) : policy.ProviderError
  (match why
    [(Unavailable) (policy.Unavailable)]
    [(Locked) (policy.Locked)]
    [(Refused) (policy.Refused)]
    [(Unsupported) (policy.Unsupported)]
    [(Stale) (policy.Stale)]
    [(Canceled) (policy.ProviderCanceled)]
    [(ResourceLimit) (policy.ProviderResource)]
    [(Deadline) (policy.ProviderDeadline)]
    [(InvalidState) (policy.InvalidState)]
    [(Corrupt) (policy.InternalCorrupt)]))

;: The credential signature algorithm for a policy algorithm.
(define (signature-algorithm [a : (& policy.Algorithm)]) : credentials.SignatureAlgorithm
  (match a
    [(Ed25519) (credentials.Ed25519)]
    [(RsaSha512) (credentials.RsaSha512)]
    [(RsaSha256) (credentials.RsaSha256)]))

;: The policy algorithm for a credential signature algorithm.
(define (policy-algorithm [a : (& credentials.SignatureAlgorithm)]) : policy.Algorithm
  (match a
    [(Ed25519) (policy.Ed25519)]
    [(RsaSha512) (policy.RsaSha512)]
    [(RsaSha256) (policy.RsaSha256)]))

;: An owned copy of a recorded failure, for repeated terminal reports.
(define (copy-failure [f : (& Failure)]) : Failure
  (match f
    [(AuthFailed e)
      (AuthFailed
        (match e
          [(InvalidConfiguration) (policy.InvalidConfiguration)]
          [(ServiceError) (policy.ServiceError)]
          [(InvalidIdentity) (policy.InvalidIdentity)]
          [(NoIdentity) (policy.NoIdentity)]
          [(NoCompatibleAlgorithm) (policy.NoCompatibleAlgorithm)]
          [(NoSupportedMethod) (policy.NoSupportedMethod)]
          [(AllCandidatesRefused) (policy.AllCandidatesRefused)]
          [(AdditionalAuthenticationRequired)
            (policy.AdditionalAuthenticationRequired)]
          [(ProviderFailed p) (policy.ProviderFailed p)]
          [(PeerDisconnect) (policy.PeerDisconnect)]
          [(Timeout) (policy.Timeout)]
          [(Canceled) (policy.Canceled)]
          [(ResourceExhausted) (policy.ResourceExhausted)]
          [(ProtocolViolation) (policy.ProtocolViolation)]))]
    [(TransportFailed t) (TransportFailed (tr.copy-failure (& t)))]
    [(NotEstablished) (NotEstablished)]
    [(EncodeFailed) (EncodeFailed)]
    [(SendRefused) (SendRefused)]))

;: Stop once: wipe the retained request bytes and keep the cause.
(define (fail! [c : (&mut Client)] [f : Failure]) : Reply
  (set! c.phase (Stopped))
  (set! c.failure f)
  (set! c.sign-attempt 0)
  (wipe! (&mut c.prefix))
  (wipe! (&mut c.signature))
  (tr.expect-pk-ok! (&mut c.transport) false)
  (Report (Failed (copy-failure (& c.failure)))))

;: Whether authentication has neither succeeded nor stopped.
(define (running? [c : (& Client)]) : bool
  (match c.phase
    [(Running) true]
    [_ false]))

;: The event repeated once authentication ended: success or the recorded failure.
(define (terminal-event [c : (& Client)]) : Event
  (match c.phase
    [(Done) (Authenticated)]
    [_ (Failed (copy-failure (& c.failure)))]))

;: Queue one encoded payload on the transport; false if it was not accepted.
(define (send-payload! [c : (&mut Client)] [payload : (& bytes)]) : bool
  (match (tr.send! (&mut c.transport) payload)
    [(Queued) true]
    [_ false]))

;: Lay out user, ssh-connection, algorithm name and key blob in one source.
(defstruct Fields
  (source buf.ByteBuf)
  (fields auth.PublicKeyFields))

;: The public-key request fields for a policy request.
(define (request-fields [r : (& policy.Request)]) : Fields
  (let
    [user (string.copy (& r.user))]
    [service (string.copy (& policy.destination-service))]
    [name (policy.algorithm-name (policy.copy-algorithm (& r.algorithm)))]
    [nu (string-length user)]
    [ns (string-length service)]
    [na (string-length name)]
    [nb r.blob.len]
    [source
      (buf.append-bytes
        (buf.append-string
          (buf.append-string
            (buf.append-string (buf.with-capacity (+ nu (+ ns (+ na nb)))) user)
            service)
          name)
        (buf.as-bytes (& r.blob)))]
    (Fields
      source
      (auth.PublicKeyFields
        (wire.SshSpan 0 nu)
        (wire.SshSpan nu ns)
        (wire.SshSpan (+ nu ns) na)
        (wire.SshSpan (+ nu (+ ns na)) nb)))))

;: Send the one ssh-userauth SERVICE_REQUEST.
(define (send-service-request! [c : (&mut Client)]) : Reply
  (let
    [name (buf.from-string (string.copy (& policy.service-name)))]
    (match (codec.encode
      (& (codec.ServiceRequest (wire.SshSpan 0 name.len)))
      (buf.as-bytes (& name))
      (& (codec.initial-context))
      (& c.limits))
      [(EncodeError _) (fail! c (EncodeFailed))]
      [(Payload p)
        (if (send-payload! c (buf.as-bytes (& p)))
          (Quiet)
          (fail! c (SendRefused)))])))

;: Encode one boolean-FALSE request from the policy's frozen candidate.
(define (send-probe! [c : (&mut Client)] [r : (& policy.Request)]) : Reply
  (let
    [f (request-fields r)]
    (match (codec.encode
      (& (codec.UserauthRequest (auth.Probe f.fields)))
      (buf.as-bytes (& f.source))
      (& (codec.initial-context))
      (& c.limits))
      [(EncodeError _) (fail! c (EncodeFailed))]
      [(Payload p)
        (set! c.requested true)
        (if (send-payload! c (buf.as-bytes (& p)))
          (Quiet)
          (fail! c (SendRefused)))])))

;: Capacity reserved for the session ID: the largest exchange hash.
(define secret-bytes : i64
  64)

;: The signing preimage, or none when the session owner cannot be read.
(defenum Signing
  (:must-use)
  (Preimage buf.ByteBuf)
  (Unreadable))

;: string(session ID) || prefix, the session ID appended by the transport
;: straight into the exact-size preimage, which is wiped when released.
(define (signing-preimage [t : (& tr.Transport)] [prefix : (& bytes)]) : Signing
  (match (tr.append-session-id-string
    t
    (buf.with-capacity (+ (+ 4 secret-bytes) (buf.bytes-length prefix))))
    [(NoSessionId out)
      (wipe-buffer out)
      (Unreadable)]
    [(SessionAppended out) (Preimage (buf.append-bytes out prefix))]))

;: Encode the TRUE prefix once, retain it, and hand out the owned preimage.
(define (prepare-sign! [c : (&mut Client)] [r : (& policy.Request)]) : Reply
  (let
    [f (request-fields r)]
    [slot : i64 (cast r.token.slot : i64)]
    (unless
      (and (>= slot 0) (< slot c.identities))
      (return (fail! c (AuthFailed (policy.ProtocolViolation)))))
    (match (codec.signed-prefix
      (& f.fields)
      (buf.as-bytes (& f.source))
      (& c.limits))
      [(EncodeError _) (fail! c (EncodeFailed))]
      [(Payload prefix)
        (match (signing-preimage (& c.transport) (buf.as-bytes (& prefix)))
          [(Unreadable)
            (wipe-buffer prefix)
            (fail! c (EncodeFailed))]
          [(Preimage data)
            (retain! (&mut c.prefix) prefix)
            (set! c.sign-attempt r.attempt)
            (set! c.sign-algorithm (policy.copy-algorithm (& r.algorithm)))
            (set!
              c.sign-width
              (match r.format
                [(Ed25519Key) 64]
                [(RsaKey width) width]))
            (Report
              (Sign
                (SignRequest
                  r.attempt
                  slot
                  (buf.from-bytes (buf.as-bytes (& r.blob)))
                  (signature-algorithm (& r.algorithm))
                  data)))])])))

;: Append only the validated signature string to the retained prefix.
(define (send-signed! [c : (&mut Client)] [attempt : i64] [now : i64]) : Reply
  (match (codec.finish-signed
    (buf.as-bytes (& c.prefix.data))
    (buf.as-bytes (& c.signature.data))
    (& c.limits))
    [(EncodeError _) (fail! c (EncodeFailed))]
    [(Payload p)
      (let
        [sent (send-payload! c (buf.as-bytes (& p)))]
        (wipe-buffer p)
        (wipe! (&mut c.prefix))
        (wipe! (&mut c.signature))
        (set! c.sign-attempt 0)
        (if sent
          (let
            [action
              (policy.command!
                (&mut c.machine)
                (policy.SignedRequestSent attempt)
                now)]
            (apply! c action now))
          (fail! c (SendRefused))))]))

;: Carry out one policy action.
(define (apply! [c : (&mut Client)] [action : policy.Action] [now : i64]) : Reply
  (let
    [reply
      (match action
        [(Waiting) (Quiet)]
        [(Stopped) (Quiet)]
        [(RequestUserauthService) (send-service-request! c)]
        [(EnumerateIdentities) (Report (Enumerate))]
        [(Probe r) (send-probe! c (& r))]
        [(Sign r) (prepare-sign! c (& r))]
        [(SendSignedRequest r) (send-signed! c r.attempt now)]
        [(DeliverBanner text language) (Report (Banner text language))]
        [(Authenticated proof)
          (set! c.phase (Done))
          (set! c.proof-algorithm proof.algorithm)
          (set! c.proof-extensions proof.extensions)
          (Report (Authenticated))]
        [(Failed e) (fail! c (AuthFailed e))])]
    (when
      (running? c)
      (tr.expect-pk-ok!
        (&mut c.transport)
        (policy.awaiting-probe? (& c.machine))))
    reply))

;: Index of a PK_OK algorithm name: 0 ssh-ed25519, 1 rsa-sha2-512,
;: 2 rsa-sha2-256, or -1 for any other name.
(define (peer-algorithm [v : (& bytes)] [name : (& wire.SshSpan)]) : i64
  (cond
    [(wire.span-equals? v name "ssh-ed25519") 0]
    [(wire.span-equals? v name "rsa-sha2-512") 1]
    [(wire.span-equals? v name "rsa-sha2-256") 2]
    [else -1]))

;: The policy view of a USERAUTH_FAILURE method list: its length and
;: whether publickey is offered.
(define (methods [v : (& bytes)] [list : (& wire.SshNameList)]) : policy.Methods
  (let
    [n (length list.names)]
    [publickey false]
    (for [i (iterator.range 0 n)]
      (when
        (wire.span-equals? v (& (array-ref list.names i)) "publickey")
        (set! publickey true)))
    (policy.Methods n publickey)))

;: Feed one peer event to the policy and apply its action.
(define (peer!
  [c : (&mut Client)]
  [event : (policy.PeerEvent input)]
  [now : i64]) : Reply
  (let
    [action (policy.peer! (&mut c.machine) event now)]
    (apply! c action now)))

;: Feed one banner; both fields borrow the decoded packet copies.
(define (banner!
  [c : (&mut Client)]
  [text : (& x str)]
  [language : (& x str)]
  [now : i64]) : Reply
  (peer! c (policy.Banner text language) now))

;: An EXT_INFO packet's generation is the transport's live one when it is
;: dequeued: only the initial one precedes the first request, and at most one
;: follows it. A generation applied at start is already known.
(define (extension! [c : (&mut Client)] [now : i64]) : Reply
  (let
    [snapshot (projection (tr.extensions (& c.transport)))]
    [generation : i64 (cast snapshot.generation : i64)]
    (if (= generation c.generation)
      (peer! c (policy.TransportControl) now)
      (begin
        (set! c.generation generation)
        (peer!
          c
          (policy.Extension
            (if c.requested
              (policy.InAuth)
              (policy.AfterInitialNewKeys))
            snapshot)
          now)))))

;: Decode one authenticated payload in the current method context.
(define (receive! [c : (&mut Client)] [payload : (& input bytes)] [now : i64]) : Reply
  (let
    [ctx
      (codec.Context
        true
        false
        (policy.awaiting-probe? (& c.machine))
        false
        false)]
    (match (codec.decode payload (& ctx) (& c.limits))
      [(Frame m)
        (match m
          [(ServiceAccept name)
            (let
              [text (buf.bytes-to-string (wire.span-bytes payload (& name)))]
              (peer! c (policy.ServiceAccepted (& text)) now))]
          [(ExtInfo _) (extension! c now)]
          [(UserauthFailure list partial)
            (peer! c (policy.Failure (methods payload (& list)) partial) now)]
          [(UserauthSuccess) (peer! c (policy.Success) now)]
          [(UserauthBanner text language)
            (let
              [t (buf.bytes-to-string (wire.span-bytes payload (& text)))]
              [l (buf.bytes-to-string (wire.span-bytes payload (& language)))]
              (banner! c (& t) (& l) now))]
          [(PublicKeyOk alg blob)
            (let
              [key : (& input bytes) (wire.span-bytes payload (& blob))]
              (match (peer-algorithm payload (& alg))
                [0 (peer! c (policy.PublicKeyOk (policy.Ed25519) key) now)]
                [1 (peer! c (policy.PublicKeyOk (policy.RsaSha512) key) now)]
                [2 (peer! c (policy.PublicKeyOk (policy.RsaSha256) key) now)]
                [_ (peer! c (policy.InvalidMessage) now)]))]
          [(or (Ignore _) (Debug _ _ _) (Unimplemented _))
            (peer! c (policy.TransportControl) now)]
          [_ (peer! c (policy.InvalidMessage) now)])]
      [_ (peer! c (policy.InvalidMessage) now)])))

;: Feed queued packets in order until one yields an event. After success no
;: further packet is taken.
(define (drain! [c : (&mut Client)] [now : i64]) : Reply
  (let
    [inbox (buf.new)]
    [result : Reply (Quiet)]
    (while (running? c)
      (match (tr.take-packet! (&mut c.transport) (&mut inbox))
        [(Empty) (break)]
        [(Packet _)
          (let
            [reply (receive! c (buf.as-bytes (& inbox)) now)]
            (random.wipe! (buf.as-mut-bytes (&mut inbox)))
            (match reply
              [(Quiet) unit]
              [(Report e)
                (close-reply result)
                (set! result (Report e))
                (break)]))]))
    (wipe-buffer inbox)
    result))

;: The wire limits the transport was started with.
(define (wire-limits [t : (& src tr.Transport)]) : wire.SshWireLimits
  (let
    [l : (& src tr.Limits) (tr.configured-limits t)]
    (tr.copy-wire (& l.wire))))

;: Adopt an established session, configure the policy and queue the
;: ssh-userauth service request. A refused session is closed once.
(define (start [session : tr.Session] [config : policy.Config] [now : i64]) : Start
  (let
    [t (tr.resume session)]
    (unless
      (and (tr.established? (& t)) (tr.has-session? (& t)))
      (tr.close t)
      (return (StartFailed (NotEstablished))))
    (let
      [initial (projection (tr.extensions (& t)))]
      [limits (wire-limits (& t))]
      [generation : i64 (cast initial.generation : i64)]
      [user (string.copy config.user)]
      (match (policy.configure config initial true now)
        [(ConfigError e)
          (tr.close t)
          (StartFailed (AuthFailed e))]
        [(ConfiguredAuth machine)
          (let
            [c
              (Client
                t
                machine
                limits
                0
                (Scratch (buf.new))
                (Scratch (buf.new))
                0
                (policy.Ed25519)
                0
                generation
                false
                user
                (policy.Ed25519)
                (policy.Extensions (cast 0 : u64) (policy.Unadvertised))
                (Running)
                (NotEstablished))]
            (let
              [action (policy.command! (&mut c.machine) (policy.Start) now)]
              (close-reply (apply! (&mut c) action now)))
            (Started c))]))))

;: With nothing to read or process, let the policy check its deadline so a
;: silent peer times out. Only this idle path ticks; each tick costs work.
(define (tick [c : Client] [now : i64] [r : bool] [w : bool]) : Stepped
  (let
    [action (policy.command! (&mut c.machine) (policy.Tick) now)]
    (match (apply! (&mut c) action now)
      [(Report e) (Stepped c e)]
      [(Quiet) (Stepped c (Idle r w))])))

;: Drive the transport once and feed its queued packets to the policy.
;: Exchange steps are passed up for the caller to answer; after authentication
;: ends every call repeats the terminal event.
(define (progress [c : Client] [now : i64]) : Stepped
  (unless
    (running? (& c))
    (let
      [e (terminal-event (& c))]
      (return (Stepped c e))))
  (let
    [s (tr.progress c.transport)]
    [event s.event]
    (set! c.transport s.transport)
    (match event
      [(Failed f)
        (let
          [r (fail! (&mut c) (TransportFailed f))]
          (match r
            [(Report e) (Stepped c e)]
            [(Quiet) (Stepped c (Busy))]))]
      [(NeedKexInit) (Stepped c (NeedKexInit))]
      [(NeedKexReply) (Stepped c (NeedKexReply))]
      [(Idle r w)
        (let
          [before (tr.inbound-queued (& c.transport))]
          (match (drain! (&mut c) now)
            [(Report e) (Stepped c e)]
            [(Quiet)
              (if (> (tuple-ref before 0) 0)
                (Stepped c (Busy))
                (tick c now r w))]))]
      [_
        (match (drain! (&mut c) now)
          [(Report e) (Stepped c e)]
          [(Quiet) (Stepped c (Busy))])])))

;: A provider identity as a policy fact, or none for an unsupported format.
(defenum Converted
  (PolicyIdentity policy.Identity)
  (Unconvertible))

;: The policy identity for provider identity `id` at snapshot `position`:
;: its key format, an owned public blob and its algorithm order.
(define (convert [id : (& src credentials.Identity)] [position : i64]) : Converted
  (let
    [parsed : (& src key.KeyBlob) (credentials.identity-key id)]
    [format
      (match (& parsed.key)
        [(Ed25519 _) (policy.Ed25519Key)]
        [(Rsa _ modulus) (policy.RsaKey modulus.magnitude.count)]
        [(OtherFormat _) (return (Unconvertible))])]
    [order
      (match (credentials.identity-algorithms id)
        [(One a)
          (policy.AlgorithmOrder
            (array (policy-algorithm (& a)) (policy.Ed25519) (policy.Ed25519))
            1)]
        [(Two a b)
          (policy.AlgorithmOrder
            (array
              (policy-algorithm (& a))
              (policy-algorithm (& b))
              (policy.Ed25519))
            2)])]
    (PolicyIdentity
      (policy.Identity
        (policy.IdentityToken
          (cast 1 : u64)
          (cast 1 : u64)
          (cast position : u64))
        format
        (buf.from-bytes (credentials.identity-public-blob id))
        order))))

;: Supply the identity snapshot owed after Enumerate, in provider order.
(define (identities!
  [c : (&mut Client)]
  [keys : (& (Slice credentials.Identity))]
  [now : i64]) : Event
  (unless (running? c) (return (terminal-event c)))
  (let
    [n (length keys)]
    [ids (__tl_make-array policy.Identity n)]
    (for [i (iterator.range 0 n)]
      (match (convert (& (array-ref keys i)) i)
        [(PolicyIdentity identity) (set! (array-ref ids i) identity)]
        [(Unconvertible)
          (return (reply-event (fail! c (AuthFailed (policy.InvalidIdentity)))))]))
    (set! c.identities n)
    (let
      [action
        (policy.command!
          (&mut c.machine)
          (policy.Identities (policy.identity-snapshot (slice-view ids 0 n)))
          now)]
      (reply-event (apply! c action now)))))

;: The caller event for an applied action: the report, or Busy if quiet.
(define (reply-event [r : Reply]) : Event
  (match r
    [(Quiet) (Busy)]
    [(Report e) e]))

;: Report a failed enumeration owed after Enumerate.
(define (enumeration-failed!
  [c : (&mut Client)]
  [why : credentials.Failure]
  [now : i64]) : Event
  (unless (running? c) (return (terminal-event c)))
  (let
    [action
      (policy.command!
        (&mut c.machine)
        (policy.EnumerationFailed (provider-error (& why)))
        now)]
    (reply-event (apply! c action now))))

;: The returned signature must use the requested algorithm and exact width.
(define (valid-signature? [c : (& Client)] [s : (& credentials.Signature)]) : bool
  (and
    (=
      (policy.algorithm-bit
        (policy-algorithm (& (credentials.signature-algorithm s))))
      (policy.algorithm-bit (policy.copy-algorithm (& c.sign-algorithm))))
    (= (buf.bytes-length (credentials.signature-bytes s)) c.sign-width)))

;: Return the provider result for a Sign request. The request is consumed
;: and wiped. After cancellation or failure the result is discarded unsent.
(define (signed!
  [c : (&mut Client)]
  [request : SignRequest]
  [result : credentials.SignResult]
  [now : i64]) : Event
  (let
    [attempt request.attempt]
    (close-sign-request request)
    (unless
      (running? c)
      (credentials.drop-sign-result result)
      (return (terminal-event c)))
    (let
      [outcome
        (match (& result)
          [(Signed s)
            (if (and (= attempt c.sign-attempt) (valid-signature? c s))
              (begin
                (retain!
                  (&mut c.signature)
                  (buf.from-bytes (credentials.signature-wire s)))
                (policy.SignatureReady))
              (policy.SigningFailed (policy.InternalCorrupt)))]
          [(SignFailed why) (policy.SigningFailed (provider-error why))])]
      (credentials.drop-sign-result result)
      (match (& outcome)
        [(SigningFailed _)
          (retain! (&mut c.prefix) (buf.new))
          (set! c.sign-attempt 0)]
        [(SignatureReady) unit])
      (let
        [action
          (policy.command!
            (&mut c.machine)
            (policy.ProviderCompleted attempt outcome)
            now)]
        (reply-event (apply! c action now))))))

;: Cancel authentication. A later provider result is discarded unsent.
(define (cancel! [c : (&mut Client)] [now : i64]) : Event
  (unless (running? c) (return (terminal-event c)))
  (let
    [action (policy.command! (&mut c.machine) (policy.Cancel) now)]
    (reply-event (apply! c action now))))

;: Supply the exact KEX_ECDH_INIT payload owed after NeedKexInit.
(define (kex-init! [c : (&mut Client)] [payload : (& bytes)]) : bool
  (tr.kex-init! (&mut c.transport) payload))

;: Supply the verified, trusted exchange output owed after NeedKexReply.
(define (kex-keys [c : Client] [keys : tr.KexKeys]) : Client
  (set! c.transport (tr.kex-keys c.transport keys))
  c)

;: Refuse the exchange. Terminal.
(define (kex-reject [c : Client]) : Client
  (set! c.transport (tr.kex-reject c.transport))
  c)

;: Read-only view of the transport, for the exchange step and diagnostics.
(define (transport [c : (& Client)]) : (& tr.Transport)
  (& c.transport))

;: Move the authenticated transport into the ssh-connection capability.
(define (connect [c : Client]) : Connect
  (unless
    (match c.phase
      [(Done) true]
      [_ false])
    (return (NotAuthenticated c)))
  (close-scratch c.prefix)
  (close-scratch c.signature)
  (Connected
    (Connection c.transport c.user c.proof-algorithm c.proof-extensions)))

;: The authenticated user name.
(define (connection-user [c : (& Connection)]) : (& str)
  (& c.user))

;: The algorithm of the accepted signature.
(define (connection-algorithm [c : (& Connection)]) : policy.Algorithm
  (policy.copy-algorithm (& c.algorithm)))

;: The server-sig-algs projection at success.
(define (connection-extensions [c : (& Connection)]) : policy.Extensions
  (policy.copy-extensions (& c.extensions)))

;: Hand the live transport to the connection layer.
(define (into-transport [c : Connection]) : tr.Transport
  c.transport)