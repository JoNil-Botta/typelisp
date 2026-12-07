;# Pure SSH client transport policy. Send the initial proposal as packet zero.
;# Feed every completed inbound packet and every outgoing message in order.
;# All offsets belong to their corresponding wire payload. The caller owns
;# packet framing, proof verification, key installation and sequence counters.
(import stdlib.byte_buf as buf)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_proposal as proposal)
(import stdlib.ssh_extensions as ext)

;: Proof of strict Curve25519, bidirectional AES128-GCM and no compression.
;: The opaque host selection can only be obtained from a successful exchange.
(defstruct StrictSuite
  (host proposal.HostKey (:opaque)))

;: Host signature algorithm selected in client preference order.
(define (host-key [suite : (& StrictSuite)]) : proposal.HostKey
  (match suite.host
    [(Ed25519) (proposal.Ed25519)]
    [(RsaSha256) (proposal.RsaSha256)]))

;: Exact bytes for SSH exchange hashing, with identification terminators removed.
(defstruct Transcript
  (client-id buf.ByteBuf)
  (server-id buf.ByteBuf)
  (client-kex buf.ByteBuf)
  (server-kex buf.ByteBuf))

;: Current method phase. NEWKEYS crosses independently in the two directions.
(defenum Phase
  (AwaitOffer)
  (AwaitInit)
  (AwaitReply)
  (AfterReply)
  (Stopped))

;: Connection-scoped state. Store inbound wire records in packet scratch;
;: keep the current exchange transcript and accepted snapshot in connection storage.
(defstruct Client
  (limits wire.SshWireLimits (:opaque))
  (transcript Transcript (:opaque))
  (phase Phase (:opaque))
  (initial bool (:opaque))
  (discard bool (:opaque))
  (send-keys bool (:opaque))
  (recv-keys bool (:opaque))
  (peer-ext bool (:opaque))
  (owe-ext bool (:opaque))
  (wide-ext bool (:opaque))
  (first-slot bool (:opaque))
  (late-used bool (:opaque))
  (auth-request bool (:opaque))
  (await-success bool (:opaque))
  (authenticated bool (:opaque))
  (extensions ext.Snapshot (:opaque)))

;: Initialization failure publishes no proposal or transcript.
(defenum Start
  (:must-use)
  (Ready Client)
  (InvalidStart))

;: Start from a completed peer identification reader and a fresh 16-byte cookie.
(define (start
  [reader : (& wire.SshIdentReader)]
  [cookie : (& bytes)]
  [lim : wire.SshWireLimits]) : Start
  (unless
    (and
      reader.complete
      (not reader.failed)
      (= (buf.bytes-length cookie) 16)
      (>= (ext.retained-budget (& lim)) 0))
    (return (InvalidStart)))
  (match (proposal.encode cookie true (& lim))
    [(EncodeError _) (InvalidStart)]
    [(Payload own)
      (let
        [ident (proposal.identification)]
        (Ready
          (Client
            lim
            (Transcript
              (buf.from-bytes-range
                (buf.as-bytes (& ident))
                0
                (- (buf.len (& ident)) 2))
              (buf.from-bytes (wire.ident-reader-line reader))
              own
              (buf.new))
            (AwaitOffer)
            true
            false
            false
            false
            false
            false
            false
            false
            false
            false
            false
            false
            (ext.initial))))]))

;: Borrow the exact identifications and proposal bytes. server-kex is populated on selection.
(define (transcript [s : (& s Client)]) : (& s Transcript)
  (& s.transcript))

;: Borrow the current complete generation. Freeze authentication choices by value in the caller.
(define (extensions [s : (& s Client)]) : (& s ext.Snapshot)
  (& s.extensions))

;: Transition result. Apply each reset immediately in its own packet direction.
;: SendUnimplemented carries the received sequence for the outgoing UNIMPLEMENTED.
;: ResetSendAndSendClientExtension requires take-client-extension! as the next outbound payload.
(defenum Action
  (Continue)
  (Selected StrictSuite)
  (VerifyReply)
  (ResetSend)
  (ResetSendAndSendClientExtension)
  (ResetReceive)
  (DiscardedGuess)
  (SendUnimplemented i64)
  (NeedMore)
  (Truncated)
  (Timeout)
  (SnapshotChanged i64)
  (Disconnected)
  (Rejected))

;: Latch failure so a subsequent packet cannot revive the connection.
(define (reject! [s : (&mut Client)]) : Action
  (set! s.phase (Stopped))
  (Rejected))

;: Whether ordinary higher-layer traffic may flow in both directions.
(define (established? [s : (& Client)]) : bool
  (and
    (match s.phase
      [(AfterReply) true]
      [_ false])
    s.send-keys
    s.recv-keys
    (not s.owe-ext)))

;: A locally initiated rekey can cross ordinary inbound packets sent under old keys.
(define (peer-traffic? [s : (& Client)]) : bool
  (or
    s.recv-keys
    (and
      (not s.initial)
      (match s.phase
        [(AwaitOffer) true]
        [_ false]))))

;: Start an exchange after an established one. For peer-initiated rekey, call
;: before submitting its decoded KEXINIT. A cookie/encoding error leaves the old state intact.
(define (begin-rekey! [s : (&mut Client)] [cookie : (& bytes)]) : bool
  (unless (and (established? s) (not s.await-success)) (return false))
  (match (proposal.encode cookie false (& s.limits))
    [(EncodeError _) false]
    [(Payload own)
      (set! s.transcript.client-kex own)
      (set! s.transcript.server-kex (buf.new))
      (set! s.initial false)
      (set! s.phase (AwaitOffer))
      (set! s.send-keys false)
      (set! s.recv-keys false)
      true]))

;: The two server EXT_INFO slots follow the peer's packet direction.
(define (extension-eligible? [s : (& Client)]) : bool
  (and
    (peer-traffic? s)
    (not
      (match s.phase
        [(Stopped) true]
        [_ false]))
    (not s.authenticated)
    (or s.first-slot (and s.auth-request (not s.late-used)))))

;: Context for the wire decoder. The authentication layer provides its outstanding probe fact.
(define (context [s : (& Client)] [public-key-probe : bool]) : codec.Context
  (codec.Context
    (extension-eligible? s)
    (match s.phase
      [(AwaitInit) true]
      [(AwaitReply) true]
      [_ false])
    public-key-probe
    false
    false))

;: Produce the mandated next client packet exactly once. Call after applying the send reset.
(define (take-client-extension! [s : (&mut Client)]) : codec.Encoded
  (unless
    (and
      (match s.phase
        [(AfterReply) true]
        [_ false])
      s.owe-ext)
    (return (codec.EncodeError (wire.SshWireError wire.error-length-range 0))))
  (match (ext.announcement (& s.limits))
    [(EncodeError e)
      (set! s.phase (Stopped))
      (codec.EncodeError e)]
    [(Payload payload)
      (set! s.owe-ext false)
      (set! s.wide-ext true)
      (codec.Payload payload)]))

;: Report the outgoing method, NEWKEYS or ordinary typed packet. KEXINIT and
;: client EXT_INFO are already accounted for by their proposal-producing calls.
(define (sent! [s : (&mut Client)] [m : (& codec.Message)]) : Action
  (when
    (or
      s.owe-ext
      (match s.phase
        [(Stopped) true]
        [_ false]))
    (return (reject! s)))
  (match m
    [(EcdhInit _)
      (unless
        (match s.phase
          [(AwaitInit) true]
          [_ false])
        (return (reject! s)))
      (set! s.phase (AwaitReply))
      (Continue)]
    [(NewKeys)
      (unless
        (and
          (match s.phase
            [(AfterReply) true]
            [_ false])
          (not s.send-keys))
        (return (reject! s)))
      (set! s.send-keys true)
      (set! s.owe-ext (and s.initial s.peer-ext))
      (if s.owe-ext
        (ResetSendAndSendClientExtension)
        (ResetSend))]
    [(Disconnect _ _ _)
      (set! s.phase (Stopped))
      (Disconnected)]
    [(or (KexInit _) (EcdhReply _ _ _) (ExtInfo _)) (reject! s)]
    [(UserauthRequest _)
      (unless (and s.send-keys (not s.authenticated)) (return (reject! s)))
      (set! s.auth-request true)
      (Continue)]
    [(or (Ignore _) (Debug _ _ _) (Unimplemented _))
      (if (or (not s.initial) s.send-keys)
        (Continue)
        (reject! s))]
    [_
      (if s.send-keys
        (Continue)
        (reject! s))]))

;: Check this before decoding a complete payload. Fragments never consume a promised guess.
(define (discard-next? [s : (& Client)]) : bool
  (and
    s.discard
    (not
      (match s.phase
        [(Stopped) true]
        [_ false]))))

;: Consume exactly one complete, framed successor without any payload dispatch.
(define (discard-guessed! [s : (&mut Client)] [wrapped : bool]) : Action
  (unless
    (and (discard-next? s) (not (and s.initial wrapped)))
    (return (reject! s)))
  (set! s.discard false)
  (DiscardedGuess))

;: EOF and timeout while waiting for the next packet are distinct terminal events.
(define (end-input! [s : (&mut Client)] [timed-out : bool]) : Action
  (set! s.phase (Stopped))
  (if timed-out
    (Timeout)
    (Truncated)))

;: Process one codec result over its original payload. wrapped reports any
;: pre-KEX receive counter wrap, even when the visible sequence is zero.
(define (received!
  [s : (&mut Client)]
  [m : codec.Result]
  [raw : (& bytes)]
  [sequence : i64]
  [wrapped : bool]) : Action
  (when
    (match s.phase
      [(Stopped) true]
      [_ false])
    (return (Rejected)))
  (when (and s.initial (not s.recv-keys) wrapped) (return (reject! s)))
  (when s.discard (return (discard-guessed! s wrapped)))
  (let
    [first-slot s.first-slot]
    [extension-ok (extension-eligible? s)]
    (set! s.first-slot false)
    (match m
      [(Malformed _) (reject! s)]
      [(PeerDisconnect _ _ _)
        (set! s.phase (Stopped))
        (Disconnected)]
      [(UnknownMessage number _)
        (if (and
          (not s.await-success)
          (if (peer-traffic? s)
            (or (< number 30) (> number 49))
            ;; RFC 4253 section 7.1 permits generic, negotiation and method
            ;; messages here. 30/31 are known Curve25519 packets out of phase.
            (and
              (not s.initial)
              (or
                (and (>= number 8) (<= number 19))
                (and (>= number 22) (<= number 29))
                (and (>= number 32) (<= number 49))))))
          (SendUnimplemented sequence)
          (reject! s))]
      [(Frame msg)
        (when
          (and
            s.await-success
            (not
              (match msg
                [(UserauthSuccess) true]
                [_ false])))
          (return (reject! s)))
        (match msg
          [(KexInit peer)
            (unless
              (and
                (match s.phase
                  [(AwaitOffer) true]
                  [_ false])
                (or (not s.initial) (= sequence 0)))
              (return (reject! s)))
            (match (proposal.select raw (& peer) s.initial)
              [(NoMatch) (reject! s)]
              [(Candidate selected)
                (set!
                  s.transcript.server-kex
                  (buf.from-bytes (wire.span-bytes raw (& peer.raw))))
                (set! s.phase (AwaitInit))
                (set! s.discard selected.wrong-guess)
                (when s.initial (set! s.peer-ext selected.peer-ext-info))
                (Selected (StrictSuite selected.host))])]
          [(EcdhReply _ _ _)
            (unless
              (match s.phase
                [(AwaitReply) true]
                [_ false])
              (return (reject! s)))
            (set! s.phase (AfterReply))
            (VerifyReply)]
          [(NewKeys)
            (unless
              (and
                (match s.phase
                  [(AfterReply) true]
                  [_ false])
                (not s.recv-keys))
              (return (reject! s)))
            (set! s.recv-keys true)
            (set! s.first-slot s.initial)
            (ResetReceive)]
          [(ExtInfo entries)
            (unless extension-ok (return (reject! s)))
            (match (ext.snapshot
              entries
              raw
              (+ 1 s.extensions.generation)
              (& s.limits))
              [(InvalidExtensions) (reject! s)]
              [(SnapshotReady next)
                (set! s.extensions next)
                (unless
                  first-slot
                  (set! s.late-used true)
                  (set! s.await-success (not s.wide-ext)))
                (SnapshotChanged s.extensions.generation)])]
          [(UserauthSuccess)
            (unless
              (and (peer-traffic? s) s.auth-request (not s.authenticated))
              (return (reject! s)))
            (set! s.authenticated true)
            (set! s.await-success false)
            (Continue)]
          [(EcdhInit _) (reject! s)]
          [(or (Ignore _) (Debug _ _ _) (Unimplemented _))
            (if (or (not s.initial) s.recv-keys)
              (Continue)
              (reject! s))]
          [_
            (if (peer-traffic? s)
              (Continue)
              (reject! s))])])))

;: Adapt a clear packet reader step without consuming another packet or changing its suffix count.
(define (received-step!
  [s : (&mut Client)]
  [step : codec.Step]
  [raw : (& bytes)]
  [wrapped : bool]) : Action
  (match step
    [(NeedMore _)
      (if (match s.phase
        [(Stopped) true]
        [_ false])
        (Rejected)
        (NeedMore))]
    [(PacketError _) (reject! s)]
    [(Complete _ sequence result) (received! s result raw sequence wrapped)]))