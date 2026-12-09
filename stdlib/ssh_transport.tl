;# Client SSH-2 transport engine over an injected duplex byte stream.
;# Move the transport through progress until it reports an event. NeedKexInit
;# and NeedKexReply hand one exchange step to the caller (kex-init!, then
;# kex-keys or kex-reject); no inbound packet is processed while either is
;# outstanding. Every complete inbound packet passes the strict policy before
;# dispatch, and authenticated higher-layer packets queue in order with their
;# receive sequence. Each direction switches to fresh AES-128-GCM state, at
;# sequence zero, right after its own NEWKEYS. Application packets wait from
;# local KEXINIT through both NEWKEYS. All packet buffers are allocated once
;# by start; per-packet codec and GCM temporaries are released by rewinding
;# the active arena after their results are copied into those buffers.
;# Every buffer is wiped on failure and when the transport is dropped.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.crypto_secret as secret)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_proposal as proposal)
(import stdlib.ssh_transport_policy as policy)
(import stdlib.ssh_aes128_gcm as gcm)
(import stdlib.ssh_extensions as ext)
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.arena)

;: Old-key packets one direction needs from KEXINIT through NEWKEYS, plus a
;: frame already in flight when rekey starts.
(define kex-packets : i64
  4)

;: Wire limits, per-key GCM budgets, and the count and byte bounds of the
;: read chunk, the inbound, outbound application and control queues, and the
;: state transitions of one progress call.
(defstruct Limits
  (wire wire.SshWireLimits)
  (keys gcm.SshPolicy)
  (read-chunk i64)
  (inbound-packets i64)
  (inbound-bytes i64)
  (outbound-packets i64)
  (outbound-bytes i64)
  (control-packets i64)
  (max-steps i64))

;: GCM budget with a reserve for the old-key exchange and every control reply.
(define (key-policy [cap : i64] [control : i64]) : gcm.SshPolicy
  (let
    [n : i64 (+ kex-packets control)]
    (gcm.SshPolicy
      (gcm.SshVolume 2147483648 1073741824 17179869184)
      (gcm.SshVolume 4294967296 4294967296 68719476736)
      (gcm.SshVolume n (* n (/ cap 16)) (* n (+ cap 20))))))

;: 32 KiB packets, 4 KiB reads, 64 packets or 128 KiB per data queue, and 16 control packets.
(define (default-limits) : Limits
  (let
    [w : wire.SshWireLimits (wire.default-limits)]
    (set! w.max-packet-length 32768)
    (Limits w (key-policy 32768 16) 4096 64 131072 64 131072 16 64)))

;: Every bound is positive, a full packet fits each data queue, and the GCM
;: reserve covers the old-key exchange and the control queue in both directions.
(define (limits-valid? [l : (& Limits)]) : bool
  (let
    [cap : i64 l.wire.max-packet-length]
    [n : i64 (+ kex-packets l.control-packets)]
    (and
      (wire.limits-valid? (& l.wire))
      (gcm.policy-valid? (& l.keys) cap)
      (> l.read-chunk 0)
      (> l.inbound-packets 0)
      (>= l.inbound-bytes cap)
      (> l.outbound-packets 0)
      (>= l.outbound-bytes cap)
      (> l.control-packets 0)
      (> l.max-steps 0)
      (>= l.keys.reserve.packets n)
      (>= l.keys.reserve.blocks (* n (/ cap 16)))
      (>= l.keys.reserve.wire-bytes (* n (+ cap 20))))))

;: One adapter attempt. Progress is positive and at most the offered view.
(defenum Io
  (:must-use)
  (Progress i64)
  (WouldBlock)
  (Eof)
  (IoFailed i64))

;: Bind the close callback to its context.
(defstruct Closer
  (context i64 (:opaque))
  (callback (-> i64 unit) (:opaque)))

;: Release the stream through its registered callback.
(define (run-closer [c : Closer]) : unit
  (c.callback c.context))

;: Move-only stream capability. Callbacks are finite and retain no buffer
;: borrows. checkpoint runs once per progress call; true cancels the transport.
(defstruct Duplex
  (:cleanup close-duplex)
  (closer Closer (:opaque) (:cleanup run-closer))
  (read (-> i64 (&mut buffer bytes) Io) (:opaque))
  (write (-> i64 (& buffer bytes) Io) (:opaque))
  (checkpoint (-> i64 bool) (:opaque)))

;: Adopt an exclusively owned stream context once.
(define (duplex
  [context : i64]
  [read : (-> i64 (&mut buffer bytes) Io)]
  [write : (-> i64 (& buffer bytes) Io)]
  [close : (-> i64 unit)]
  [checkpoint : (-> i64 bool)]) : Duplex
  (Duplex (Closer context close) read write checkpoint))

;: The stream until the first terminal failure closes it.
(defenum Link
  (:cleanup close-link)
  (Live Duplex (:owned))
  (Closed))

;: Outbound protection: clear before the first NEWKEYS, then a GCM seal state.
(defenum SendKeys
  (:cleanup close-send-keys)
  (ClearSend)
  (SealSend gcm.SshSealState (:owned)))

;: Inbound protection: clear before the peer NEWKEYS, then a GCM open state.
(defenum RecvKeys
  (:cleanup close-recv-keys)
  (ClearRecv)
  (OpenRecv gcm.SshOpenState (:owned)))

;: Outbound key material held from kex-keys until NEWKEYS is sent.
(defenum NextSeal
  (:cleanup close-next-seal)
  (NoNextSeal)
  (NextSealMaterial gcm.SshSealMaterial (:owned)))

;: Inbound key material held from kex-keys until the peer NEWKEYS arrives.
(defenum NextOpen
  (:cleanup close-next-open)
  (NoNextOpen)
  (NextOpenMaterial gcm.SshOpenMaterial (:owned)))

;: Output of one verified, trusted exchange step: the client direction
;: material (A/C to seal, B/D to open), the trusted public host key blob, and
;: the 32-byte session ID owner. The first exchange's owner becomes the
;: transport's session ID; a rekey's owner must equal it and is closed.
(defstruct KexKeys
  (:cleanup close-kex-keys)
  (seal gcm.SshSealMaterial (:owned))
  (open gcm.SshOpenMaterial (:owned))
  (host-blob buf.ByteBuf)
  (session secret.SecretFixed (:owned)))

;: Terminal causes. Every one closes the stream exactly once.
(defenum Failure
  (ProtocolViolation)
  (AuthenticationFailed)
  (HardLimit)
  (Truncated)
  (StreamError i64)
  (AdapterFault)
  (Canceled)
  (RandomFailure)
  (QueueOverflow)
  (KeysRejected)
  (PeerDisconnected i64))

;: Result of one progress call. Idle reports the blocked read and write
;: interests; Idle with neither waits for the caller. Busy has more work now.
(defenum Event
  (Idle bool bool)
  (Busy)
  (NeedKexInit)
  (NeedKexReply)
  (Established)
  (RekeyDone)
  (PacketReady)
  (Failed Failure))

;: The exchange step the caller owes.
(defenum Await
  (Free)
  (AwaitInit)
  (AwaitKeys))

;: The selected suite of the current exchange.
(defenum Suite
  (NoSuite)
  (HaveSuite policy.StrictSuite))

;: Overwrite the whole capacity of a buffer with zero bytes.
(define (wipe-all! [b : (&mut buf.ByteBuf)]) : unit
  (set! b.len (buf.capacity b))
  (random.wipe! (buf.as-mut-bytes b)))

;: Field cleanup hook: wipe the whole buffer before it is released.
(define (wipe-buffer [b : buf.ByteBuf]) : unit
  (wipe-all! (&mut b)))

;: A preallocated ring of `uint32 sequence || uint32 length || payload`
;: records. Popped and abandoned bytes are wiped.
(defstruct Ring
  (:cleanup close-ring)
  (data buf.ByteBuf (:cleanup wipe-buffer))
  (head i64)
  (used i64)
  (count i64)
  (bytes i64))

;: A packet copied into the caller's buffer, with its receive sequence, or none.
(defenum Received
  (Packet u32)
  (Empty))

;: Admission of one outbound application payload.
(defenum Send
  (:must-use)
  (Queued)
  (Backpressure)
  (Refused))

;: A zero-filled buffer whose length and capacity are `n`.
(define (zeroed [n : i64]) : buf.ByteBuf
  (buf.from-array (__tl_make-array u8 n)))

;: An empty ring over `size` preallocated bytes.
(define (ring-new [size : i64]) : Ring
  (Ring (zeroed size) 0 0 0 0))

;: Physical index of logical `offset` from the ring head.
(define (ring-index [r : (& Ring)] [offset : i64]) : i64
  (% (+ r.head offset) (buf.len (& r.data))))

;: Store one byte at logical `offset`.
(define (ring-set! [r : (&mut Ring)] [offset : i64] [value : u8]) : unit
  (let
    [i : i64 (ring-index r offset)]
    (buf.bytes-set! (buf.as-mut-bytes (&mut r.data)) i value)))

;: Load the byte at logical `offset`.
(define (ring-get [r : (& Ring)] [offset : i64]) : u8
  (buf.ref (& r.data) (ring-index r offset)))

;: Store `value` as a big-endian u32 at logical `offset`.
(define (ring-u32! [r : (&mut Ring)] [offset : i64] [value : i64]) : unit
  (for [i (iterator.range 0 4)]
    (ring-set!
      r
      (+ offset i)
      (cast (bit-and (shr value (* 8 (- 3 i))) 255) : u8))))

;: Load the big-endian u32 at logical `offset`.
(define (ring-read-u32 [r : (& Ring)] [offset : i64]) : i64
  (let
    [v : i64 0]
    (for [i (iterator.range 0 4)]
      (set! v (bit-or (shl v 8) (cast (ring-get r (+ offset i)) : i64))))
    v))

;: Append one record if it fits. Never allocates.
(define (ring-push! [r : (&mut Ring)] [seq : u32] [payload : (& bytes)]) : bool
  (let
    [n : i64 (buf.bytes-length payload)]
    [at : i64 r.used]
    (when (> (+ (+ at 8) n) (buf.len (& r.data))) (return false))
    (ring-u32! r at (cast seq : i64))
    (ring-u32! r (+ at 4) n)
    (for [i (iterator.range 0 n)]
      (ring-set! r (+ (+ at 8) i) (buf.bytes-ref payload i)))
    (set! r.used (+ (+ at 8) n))
    (set! r.count (+ r.count 1))
    (set! r.bytes (+ r.bytes n))
    true))

;: Copy the oldest record into out, wiping its ring bytes. out grows only
;: when its capacity is below the payload length.
(define (ring-pop! [r : (&mut Ring)] [out : (&mut buf.ByteBuf)]) : Received
  (when (= r.count 0) (return (Empty)))
  (let
    [seq : i64 (ring-read-u32 r 0)]
    [n : i64 (ring-read-u32 r 4)]
    (set! out.len 0)
    (wire.buffer-reserve! out n)
    (set! out.len n)
    (for [i (iterator.range 0 n)]
      (buf.bytes-set! (buf.as-mut-bytes out) i (ring-get r (+ 8 i))))
    (for [i (iterator.range 0 (+ 8 n))]
      (ring-set! r i (cast 0 : u8)))
    (set! r.head (ring-index r (+ 8 n)))
    (set! r.used (- r.used (+ 8 n)))
    (set! r.count (- r.count 1))
    (set! r.bytes (- r.bytes n))
    (Packet (cast seq : u32))))

;: Wipe every ring byte and drop all records.
(define (ring-wipe! [r : (&mut Ring)]) : unit
  (random.wipe! (buf.as-mut-bytes (&mut r.data)))
  (set! r.head 0)
  (set! r.used 0)
  (set! r.count 0)
  (set! r.bytes 0))

;: Append to a preallocated buffer. Traps instead of growing, so a copy made
;: inside a rewound per-packet region never allocates.
(define (append-fixed! [dst : (&mut buf.ByteBuf)] [src : (& bytes)]) : unit
  (let
    [n : i64 (buf.bytes-length src)]
    (wire.check-equal
      (if (<= (+ (buf.len dst) n) (buf.capacity dst))
        1
        0)
      1)
    (wire.buffer-append! dst src 0 n)))

;: Replace the contents of a preallocated buffer without allocating.
(define (load! [dst : (&mut buf.ByteBuf)] [src : (& bytes)]) : unit
  (set! dst.len 0)
  (append-fixed! dst src))

;: Live transport. Move-only; dropping it wipes every buffer and closes the stream.
(defstruct Transport
  (:cleanup close)
  (link Link (:owned) (:opaque))
  (send-keys SendKeys (:owned) (:opaque))
  (recv-keys RecvKeys (:owned) (:opaque))
  (next-seal NextSeal (:owned) (:opaque))
  (next-open NextOpen (:owned) (:opaque))
  (session secret.SecretFixed (:owned) (:opaque))
  (control Ring (:owned) (:opaque))
  (app Ring (:owned) (:opaque))
  (inbound Ring (:owned) (:opaque))
  (inbuf buf.ByteBuf (:opaque) (:cleanup wipe-buffer))
  (work buf.ByteBuf (:opaque) (:cleanup wipe-buffer))
  (pad buf.ByteBuf (:opaque) (:cleanup wipe-buffer))
  (out buf.ByteBuf (:opaque) (:cleanup wipe-buffer))
  (reply buf.ByteBuf (:opaque) (:cleanup wipe-buffer))
  (fill (-> (&mut out bytes) random.ResultFillRandom) (:opaque))
  (limits Limits (:opaque))
  (ident wire.SshIdentReader (:opaque))
  (negotiating bool (:opaque))
  (policy policy.Client (:opaque))
  (reader wire.SshPacketReader (:opaque))
  (in-pos i64 (:opaque))
  (in-end i64 (:opaque))
  (send-seq u32 (:opaque))
  (recv-seq u32 (:opaque))
  (recv-wrapped bool (:opaque))
  (out-pos i64 (:opaque))
  (urgent buf.ByteBuf (:opaque))
  (await Await (:opaque))
  (suite Suite (:opaque))
  (host-blob buf.ByteBuf (:opaque))
  (has-session bool (:opaque))
  (kex-active bool (:opaque))
  (kex-out bool (:opaque))
  (send-switched bool (:opaque))
  (recv-switched bool (:opaque))
  (rekey-wanted bool (:opaque))
  (switch-send-due bool (:opaque))
  (switch-recv-due bool (:opaque))
  (established bool (:opaque))
  (note i64 (:opaque))
  (noted bool (:opaque))
  (failure Failure (:opaque))
  (failed bool (:opaque))
  (released bool (:opaque))
  (probe bool (:opaque)))

;: Construction result. A rejected configuration closes the stream.
(defenum Start
  (:cleanup close-start)
  (:must-use)
  (Started Transport (:owned))
  (InvalidStart))

;: Copy wire limits out of a borrowed place.
(define (copy-wire [l : (& wire.SshWireLimits)]) : wire.SshWireLimits
  (wire.SshWireLimits
    l.max-identification-bytes
    l.max-banner-lines
    l.max-banner-line-bytes
    l.max-banner-bytes
    l.max-packet-length
    l.max-string-bytes
    l.max-name-list-bytes
    l.max-name-list-entries
    l.max-mpint-bytes))

;: A placeholder policy for the identification phase, started from our own
;: identification line. It is never consulted before the peer identification
;: completes and replaces it. Valid limits cannot make it fail.
(define (idle-policy [lim : wire.SshWireLimits]) : policy.Client
  (let
    [r (wire.ident-reader-new (copy-wire (& lim)) false)]
    [id (proposal.identification)]
    [cookie (zeroed 16)]
    (match (wire.ident-reader-next! (&mut r) (buf.as-bytes (& id)))
      [(SshIdentComplete _) unit]
      [_ (wire.check-equal 0 1)])
    (match (policy.start (& r) (buf.as-bytes (& cookie)) lim)
      [(Ready c) c]
      [(InvalidStart) (io.panic "ssh_transport: placeholder policy")])))

;: Allocate every buffer once, queue the identification line and take the stream.
(define (start
  [stream : Duplex]
  [fill : (-> (&mut out bytes) random.ResultFillRandom)]
  [l : Limits]) : Start
  (unless (limits-valid? (& l)) (close-duplex stream) (return (InvalidStart)))
  (let
    [cap : i64 l.wire.max-packet-length]
    [reader
      (wire.packet-reader-new (copy-wire (& l.wire)) (wire.SshFrameClear))]
    [out (buf.with-capacity (+ cap 20))]
    [id (proposal.identification)]
    (wire.buffer-reserve! (&mut reader.body) (+ cap 16))
    (load! (&mut out) (buf.as-bytes (& id)))
    (Started
      (Transport
        (Live stream)
        (ClearSend)
        (ClearRecv)
        (NoNextSeal)
        (NoNextOpen)
        (secret.fixed-zero (secret.Secret32))
        (ring-new (* l.control-packets (+ cap 8)))
        (ring-new (+ l.outbound-bytes (* 8 l.outbound-packets)))
        (ring-new (+ l.inbound-bytes (* 8 l.inbound-packets)))
        (zeroed l.read-chunk)
        (buf.with-capacity cap)
        (zeroed wire.max-padding-length)
        out
        (buf.with-capacity cap)
        fill
        l
        (wire.ident-reader-new (copy-wire (& l.wire)) true)
        false
        (idle-policy (copy-wire (& l.wire)))
        reader
        0
        0
        (cast 0 : u32)
        (cast 0 : u32)
        false
        0
        (buf.new)
        (Free)
        (NoSuite)
        (buf.new)
        false
        true
        false
        false
        false
        false
        false
        false
        false
        0
        false
        (ProtocolViolation)
        false
        false
        false))))

;: Poison once and wipe every plaintext, ciphertext and unread byte. settle
;: then releases the keys and closes the stream before the driving call returns.
(define (fail! [t : (&mut Transport)] [f : Failure]) : unit
  (unless
    t.failed
    (set! t.failed true)
    (set! t.failure f)
    (match (policy.reject! (&mut t.policy))
      [_ unit])
    (wipe-all! (&mut t.inbuf))
    (wipe-all! (&mut t.work))
    (wipe-all! (&mut t.pad))
    (wipe-all! (&mut t.out))
    (wipe-all! (&mut t.reply))
    (wipe-all! (&mut t.reader.body))
    (wipe-all! (&mut t.urgent))
    (set! t.work.len 0)
    (set! t.out.len 0)
    (set! t.reply.len 0)
    (set! t.urgent.len 0)
    (set! t.in-pos 0)
    (set! t.in-end 0)
    (set! t.out-pos 0)
    (ring-wipe! (&mut t.control))
    (ring-wipe! (&mut t.app))
    (ring-wipe! (&mut t.inbound))))

;: Record a non-failure event for the next progress result.
(define (note! [t : (&mut Transport)] [e : Event]) : unit
  (set!
    t.note
    (match e
      [(NeedKexInit) 1]
      [(NeedKexReply) 2]
      [(Established) 3]
      [(RekeyDone) 4]
      [_ 5]))
  (set! t.noted true))

;: Copy a failure out of a borrowed place.
(define (copy-failure [f : (& Failure)]) : Failure
  (match f
    [(ProtocolViolation) (ProtocolViolation)]
    [(AuthenticationFailed) (AuthenticationFailed)]
    [(HardLimit) (HardLimit)]
    [(Truncated) (Truncated)]
    [(StreamError code) (StreamError code)]
    [(AdapterFault) (AdapterFault)]
    [(Canceled) (Canceled)]
    [(RandomFailure) (RandomFailure)]
    [(QueueOverflow) (QueueOverflow)]
    [(KeysRejected) (KeysRejected)]
    [(PeerDisconnected code) (PeerDisconnected code)]))

;: The terminal Failed event for the recorded failure.
(define (failed-event [t : (& Transport)]) : Event
  (Failed (copy-failure (& t.failure))))

;: Whether the first exchange completed and the transport has not failed.
(define (established? [t : (& Transport)]) : bool
  (and t.established (not t.failed)))

;: Whether the first exchange supplied the session ID.
(define (has-session? [t : (& Transport)]) : bool
  t.has-session)

;: The session ID owner, the first exchange hash. Valid once has-session? is
;: true; lent at NeedKexInit of a rekey for the exchange's rekey mode.
(define (session-id [t : (& Transport)]) : (& secret.SecretFixed)
  (& t.session))

;: The caller's buffer with SSH string(session ID) appended, or the buffer
;: unchanged before the first exchange or when the owner cannot be read.
(defenum SessionString
  (:must-use)
  (SessionAppended buf.ByteBuf)
  (NoSessionId buf.ByteBuf))

;: Append SSH string(session ID) to out, reading the owner once, for the
;: userauth signing preimage. Size out's capacity to avoid a reallocation copy.
(define (append-session-id-string [t : (& Transport)] [out : buf.ByteBuf]) : SessionString
  (unless t.has-session (return (NoSessionId out)))
  (let
    [n (secret.fixed-length (& t.session))]
    (match (unsafe
      (secret.fixed-read-pointer (& t.session) 0 n))
      [(SecretReadErr _) (NoSessionId out)]
      [(SecretReadOk data)
        (let
          [result (wire.push-uint32 out n)]
          (for [i (iterator.range 0 n)]
            (set!
              result
              (buf.push
                result
                (unsafe
                  (ptr-read (ptr-offset data i))))))
          (SessionAppended result))])))

;: The trusted host key blob of the latest exchange.
(define (host-blob [t : (& Transport)]) : (& bytes)
  (buf.as-bytes (& t.host-blob)))

;: Exact identification and KEXINIT bytes of the current exchange.
(define (transcript [t : (& Transport)]) : (& policy.Transcript)
  (policy.transcript (& t.policy)))

;: Current live EXT_INFO generation.
(define (extensions [t : (& Transport)]) : (& ext.Snapshot)
  (policy.extensions (& t.policy)))

;: Host-key algorithm of the current exchange. Valid from NeedKexInit.
(define (host-key [t : (& Transport)]) : proposal.HostKey
  (match (& t.suite)
    [(HaveSuite s) (policy.host-key s)]
    [(NoSuite) (proposal.Ed25519)]))

;: The exact KEX_ECDH_REPLY payload while NeedKexReply is outstanding.
(define (kex-reply [t : (& Transport)]) : (& bytes)
  (buf.as-bytes (& t.reply)))

;: Inbound queue occupancy in packets and payload bytes.
(define (inbound-queued [t : (& Transport)]) : (Tuple i64 i64)
  (tuple t.inbound.count t.inbound.bytes))

;: Next send and receive sequence numbers.
(define (sequences [t : (& Transport)]) : (Tuple u32 u32)
  (tuple t.send-seq t.recv-seq))

;: The unread input suffix and whether a partial frame is buffered.
(define (unread [t : (& Transport)]) : (Tuple i64 bool)
  (tuple (- t.in-end t.in-pos) (wire.packet-reader-mid-packet? (& t.reader))))

;: The limits the transport was started with.
(define (configured-limits [t : (& Transport)]) : (& Limits)
  (& t.limits))

;: Queue an engine-generated payload ahead of application data, failing on overflow.
(define (push-control! [t : (&mut Transport)] [payload : (& bytes)]) : unit
  (unless
    (and
      (< t.control.count t.limits.control-packets)
      (ring-push! (&mut t.control) (cast 0 : u32) payload))
    (fail! t (QueueOverflow))))

;: The local KEXINIT payload the policy recorded for the current exchange.
(define (client-kex [c : (& s policy.Client)]) : (& s bytes)
  (let
    [tr : (& s policy.Transcript) (policy.transcript c)]
    (buf.as-bytes (& tr.client-kex))))

;: Queue the recorded local KEXINIT.
(define (push-client-kex! [t : (&mut Transport)]) : unit
  (unless
    (and
      (< t.control.count t.limits.control-packets)
      (ring-push! (&mut t.control) (cast 0 : u32) (client-kex (& t.policy))))
    (fail! t (QueueOverflow))))

;: Fill a fresh 16-byte cookie into the padding buffer. False on RNG failure.
(define (fill-cookie! [t : (&mut Transport)]) : bool
  (match (t.fill
    (buf.bytes-mut-slice-view (buf.as-mut-bytes (&mut t.pad)) 0 16))
    [(OkFillRandom) true]
    [(ErrFillRandom _)
      (fail! t (RandomFailure))
      false]))

;: Wipe the padding and cookie scratch buffer.
(define (wipe-pad! [t : (&mut Transport)]) : unit
  (random.wipe! (buf.as-mut-bytes (&mut t.pad))))

;: Begin a rekey from established state with a fresh cookie and queue KEXINIT.
(define (begin-rekey! [t : (&mut Transport)]) : bool
  (unless (fill-cookie! t) (return false))
  (let
    [ok : bool
      (policy.begin-rekey!
        (&mut t.policy)
        (buf.bytes-slice-view (buf.as-bytes (& t.pad)) 0 16))]
    (wipe-pad! t)
    (unless ok (return false))
    (set! t.kex-active true)
    (set! t.kex-out true)
    (set! t.send-switched false)
    (set! t.recv-switched false)
    (set! t.rekey-wanted false)
    (set! t.suite (NoSuite))
    (push-client-kex! t)
    (not t.failed)))

;: Request a local rekey. It starts once the current exchange has finished.
(define (rekey! [t : (&mut Transport)]) : bool
  (unless (established? t) (return false))
  (set! t.rekey-wanted true)
  true)

;: Complete an exchange once both directions switched and the policy is established.
(define (finish-exchange! [t : (&mut Transport)]) : unit
  (when
    (and
      t.kex-active
      t.send-switched
      t.recv-switched
      (policy.established? (& t.policy)))
    (set! t.kex-active false)
    (if t.established
      (note! t (RekeyDone))
      (begin
        (set! t.established true)
        (note! t (Established))))))

;: Install the fresh send direction at sequence zero right after sealing NEWKEYS.
(define (switch-send [t : Transport]) : Transport
  (let
    [zero : u32 (cast 0 : u32)]
    (match t.next-seal
      [(NoNextSeal)
        (fail! (&mut t) (KeysRejected))
        t]
      [(NextSealMaterial m)
        (set! t.next-seal (NoNextSeal))
        (match (match (ann t.send-keys : SendKeys)
          [(ClearSend) (gcm.new-seal m zero t.limits.keys (& t.limits.wire))]
          [(SealSend old)
            (gcm.rekey-seal
              (gcm.SealHandoff old m)
              zero
              t.limits.keys
              (& t.limits.wire))])
          [(SealStateOk state)
            (set! t.send-keys (SealSend state))
            (set! t.send-seq zero)
            (set! t.kex-out false)
            (set! t.send-switched true)
            t]
          [(InvalidSealState)
            (set! t.send-keys (ClearSend))
            (fail! (&mut t) (KeysRejected))
            t])])))

;: Install the fresh receive direction at sequence zero right after NEWKEYS.
(define (switch-recv [t : Transport]) : Transport
  (let
    [zero : u32 (cast 0 : u32)]
    (match t.next-open
      [(NoNextOpen)
        (fail! (&mut t) (KeysRejected))
        t]
      [(NextOpenMaterial m)
        (set! t.next-open (NoNextOpen))
        (match (match (ann t.recv-keys : RecvKeys)
          [(ClearRecv) (gcm.new-open m zero t.limits.keys (& t.limits.wire))]
          [(OpenRecv old)
            (gcm.rekey-open
              (gcm.OpenHandoff old m)
              zero
              t.limits.keys
              (& t.limits.wire))])
          [(OpenStateOk state)
            (set! t.recv-keys (OpenRecv state))
            (wire.packet-reader-set-mode! (&mut t.reader) (wire.SshFrameAesGcm))
            (set! t.recv-seq zero)
            (set! t.recv-wrapped false)
            (set! t.recv-switched true)
            t]
          [(InvalidOpenState)
            (set! t.recv-keys (ClearRecv))
            (fail! (&mut t) (KeysRejected))
            t])])))

;: Release keys, pending material and the stream of a failed transport once.
(define (release [t : Transport]) : Transport
  (close-send-keys t.send-keys)
  (set! t.send-keys (ClearSend))
  (close-recv-keys t.recv-keys)
  (set! t.recv-keys (ClearRecv))
  (close-next-seal t.next-seal)
  (set! t.next-seal (NoNextSeal))
  (close-next-open t.next-open)
  (set! t.next-open (NoNextOpen))
  (secret.close-fixed t.session)
  (set! t.session (secret.fixed-zero (secret.Secret32)))
  (set! t.has-session false)
  (close-link t.link)
  (set! t.link (Closed))
  (set! t.released true)
  t)

;: Apply the owner moves requested by the last transition, in order.
(define (settle [t : Transport]) : Transport
  (when
    (and t.switch-send-due (not t.failed))
    (set! t.switch-send-due false)
    (set! t (switch-send t))
    (finish-exchange! (&mut t)))
  (when
    (and t.switch-recv-due (not t.failed))
    (set! t.switch-recv-due false)
    (set! t (switch-recv t))
    (finish-exchange! (&mut t)))
  (when (and t.failed (not t.released)) (set! t (release t)))
  t)

;: Free the temporaries one step allocated after `mark` in the active arena.
;: Callers first copy every result into preallocated buffers and keep no
;: handle allocated after `mark`; per-exchange policy state is never
;: allocated inside such a region.
(unsafe
  (define (rewind-step! [mark : arena.ArenaMark]) : unit
    (unsafe
      ;; lint-allow: raw-arena-op -- #10635: with-scratch falsely rejects gcm seal!/open!; nothing allocated after mark outlives this call.
      (arena.rewind mark))))

;: Policy action codes carried out of a scratch arena.
(define (action-code [a : policy.Action]) : i64
  (match a
    [(Continue) 0]
    [(ResetSend) 1]
    [(ResetSendAndSendClientExtension) 2]
    [_ -1]))

;: Report one sealed outbound payload in work to the policy and apply its send reset.
(define (account-sent! [t : (&mut Transport)]) : unit
  (let
    [mark (arena.mark)]
    [code : i64
      (let
        [ctx (policy.context (& t.policy) false)]
        (action-code
          (match (codec.decode
            (buf.as-bytes (& t.work))
            (& ctx)
            (& t.limits.wire))
            [(Frame m) (policy.sent! (&mut t.policy) (& m))]
            [(PeerDisconnect code desc lang)
              (policy.sent!
                (&mut t.policy)
                (& (codec.Disconnect code desc lang)))]
            [(UnknownMessage number body)
              (policy.sent! (&mut t.policy) (& (codec.Unknown number body)))]
            [(Malformed _) (policy.reject! (&mut t.policy))])))]
    ; Decoding and accounting retain nothing; drop their temporaries.
    (unsafe
      (rewind-step! mark))
    (cond
      [(= code 0) unit]
      [(= code 1) (set! t.switch-send-due true)]
      [(= code 2)
        (set! t.switch-send-due true)
        ; Once per connection: the client EXT_INFO the policy owes next.
        (match (policy.take-client-extension! (&mut t.policy))
          [(Payload p) (set! t.urgent p)]
          [(EncodeError _) (fail! t (ProtocolViolation))])]
      [else (fail! t (ProtocolViolation))])))

;: The packet sequence number after `seq`.
(define (advance [seq : u32]) : u32
  (+ seq (cast 1 : u32)))

;: Frame, pad, protect and account the payload in work, leaving the wire
;: bytes in out. Temporaries are rewound; work and padding are wiped after.
;: KEXINIT and the client EXT_INFO were accounted for by the policy calls
;: that produced them.
(define (seal-payload! [t : (&mut Transport)] [account : bool]) : unit
  (let
    [mode : wire.SshFrameMode
      (match (& t.send-keys)
        [(ClearSend) (wire.SshFrameClear)]
        [(SealSend _) (wire.SshFrameAesGcm)])]
    [padding : i64
      (match (wire.frame-plan (& mode) (buf.len (& t.work)) (& t.limits.wire))
        [(SshFramePlanErr _) -1]
        [(SshFramePlanOk plan) plan.padding-length])]
    (when (< padding 0) (fail! t (ProtocolViolation)) (return unit))
    (match (t.fill
      (buf.bytes-mut-slice-view (buf.as-mut-bytes (&mut t.pad)) 0 padding))
      [(ErrFillRandom _)
        (fail! t (RandomFailure))
        (return unit)]
      [(OkFillRandom) unit])
    (let
      [mark (arena.mark)]
      ; 0 sealed or clear, 1 sealed with RekeyRequired, 2 hard limit, 3 framing error.
      [code : i64
        (match (wire.encode-frame
          (& mode)
          (buf.as-bytes (& t.work))
          (buf.bytes-slice-view (buf.as-bytes (& t.pad)) 0 padding)
          (& t.limits.wire))
          [(SshFrameErr _) 3]
          [(SshFrameOk frame)
            (let
              [n : i64 (- (buf.len (& frame)) wire.frame-header-length)]
              [result : i64
                (match t.send-keys
                  [(ClearSend)
                    (load! (&mut t.out) (buf.as-bytes (& frame)))
                    0]
                  [(SealSend state)
                    (if (gcm.can-seal?
                      (& state)
                      t.send-seq
                      (buf.bytes-slice-view
                        (buf.as-bytes (& frame))
                        0
                        wire.frame-header-length)
                      n)
                      (match (gcm.seal!
                        (&mut state)
                        t.send-seq
                        (buf.bytes-slice-view
                          (buf.as-bytes (& frame))
                          0
                          wire.frame-header-length)
                        (buf.bytes-slice-view
                          (buf.as-bytes (& frame))
                          wire.frame-header-length
                          n))
                        [(SealRejected) 2]
                        [(Sealed packet status)
                          (load! (&mut t.out) (gcm.header (& packet)))
                          (append-fixed!
                            (&mut t.out)
                            (gcm.ciphertext (& packet)))
                          (append-fixed! (&mut t.out) (gcm.tag (& packet)))
                          (match status
                            [(RekeyRequired) 1]
                            [_ 0])])
                      2)])]
              (random.wipe! (buf.as-mut-bytes (&mut frame)))
              result)])]
      ; The frame and sealed segments were copied into out; the sealing
      ; state keeps no allocation, so drop every per-packet temporary.
      (unsafe
        (rewind-step! mark))
      (wipe-pad! t)
      (cond
        [(= code 3) (fail! t (ProtocolViolation))]
        [(= code 2) (fail! t (HardLimit))]
        [else
          (set! t.out-pos 0)
          (set! t.send-seq (advance t.send-seq))
          ; A soft signal from a key already being replaced needs no second exchange.
          (when (and (= code 1) (not t.kex-active)) (set! t.rekey-wanted true))
          (when account (account-sent! t))])
      (random.wipe! (buf.as-mut-bytes (&mut t.work)))
      (set! t.work.len 0))))

;: Whether application packets may be sealed now.
(define (app-open? [t : (& Transport)]) : bool
  (and t.established (not t.kex-out) (policy.established? (& t.policy))))

;: Whether a frame is still in flight in out.
(define (has-frame? [t : (& Transport)]) : bool
  (> (buf.len (& t.out)) 0))

;: Seal the next payload by priority when no frame is in flight.
(define (prepare-frame! [t : (&mut Transport)]) : unit
  (when (or (has-frame? t) t.switch-send-due) (return unit))
  (when
    (and t.rekey-wanted (not t.kex-active) (policy.established? (& t.policy)))
    (unless (begin-rekey! t) (return unit)))
  (cond
    [(> (buf.len (& t.urgent)) 0)
      (load! (&mut t.work) (buf.as-bytes (& t.urgent)))
      (set! t.urgent.len 0)
      (seal-payload! t false)
      (finish-exchange! t)]
    [(> t.control.count 0)
      (match (ring-pop! (&mut t.control) (&mut t.work))
        [(Packet _)
          (seal-payload! t (!= (buf.ref (& t.work) 0) (cast 20 : u8)))
          (finish-exchange! t)]
        [(Empty) unit])]
    [(and (> t.app.count 0) (app-open? t))
      (match (ring-pop! (&mut t.app) (&mut t.work))
        [(Packet _) (seal-payload! t true)]
        [(Empty) unit])]
    [else unit]))

;: Offer bytes to the adapter write function of a live stream.
(define (call-write [link : (& Link)] [view : (& bytes)]) : Io
  (match link
    [(Live d) (d.write d.closer.context view)]
    [(Closed) (IoFailed 0)]))

;: One write attempt on the frame in flight. Returns whether bytes moved.
(define (write-once! [t : (&mut Transport)]) : bool
  (let
    [offered : i64 (- (buf.len (& t.out)) t.out-pos)]
    [io : Io
      (call-write
        (& t.link)
        (buf.bytes-slice-view (buf.as-bytes (& t.out)) t.out-pos offered))]
    (match io
      [(Progress n)
        (unless
          (and (> n 0) (<= n offered))
          (fail! t (AdapterFault))
          (return false))
        (set! t.out-pos (+ t.out-pos n))
        (when
          (= t.out-pos (buf.len (& t.out)))
          (random.wipe! (buf.as-mut-bytes (&mut t.out)))
          (set! t.out.len 0)
          (set! t.out-pos 0))
        true]
      [(WouldBlock) false]
      [(Eof)
        (fail! t (Truncated))
        false]
      [(IoFailed code)
        (fail! t (StreamError code))
        false])))

;: Inbound packets are processed only while no exchange step is owed and the
;: inbound queue can take one more maximal packet.
(define (input-open? [t : (& Transport)]) : bool
  (and
    (match t.await
      [(Free) true]
      [_ false])
    (< t.inbound.count t.limits.inbound-packets)
    (<=
      (+ t.inbound.bytes t.limits.wire.max-packet-length)
      t.limits.inbound-bytes)))

;: One read attempt into the drained input buffer. Returns whether bytes moved.
(define (read-once! [t : (&mut Transport)]) : bool
  (let
    [offered : i64 (buf.len (& t.inbuf))]
    [io : Io
      (match (& t.link)
        [(Live d) (d.read d.closer.context (buf.as-mut-bytes (&mut t.inbuf)))]
        [(Closed) (IoFailed 0)])]
    (match io
      [(Progress n)
        (unless
          (and (> n 0) (<= n offered))
          (fail! t (AdapterFault))
          (return false))
        (set! t.in-pos 0)
        (set! t.in-end n)
        true]
      [(WouldBlock) false]
      [(Eof)
        (match (policy.end-input! (&mut t.policy) false)
          [_ unit])
        (fail! t (Truncated))
        false]
      [(IoFailed code)
        (fail! t (StreamError code))
        false])))

;: Start the policy from the completed peer identification and queue KEXINIT.
(define (start-policy! [t : (&mut Transport)]) : unit
  (unless (fill-cookie! t) (return unit))
  (match (policy.start
    (& t.ident)
    (buf.bytes-slice-view (buf.as-bytes (& t.pad)) 0 16)
    (copy-wire (& t.limits.wire)))
    [(InvalidStart)
      (wipe-pad! t)
      (fail! t (ProtocolViolation))]
    [(Ready c)
      (wipe-pad! t)
      (set! t.policy c)
      (set! t.negotiating true)
      (set! t.kex-out true)
      (push-client-kex! t)]))

;: IGNORE, UNIMPLEMENTED and DEBUG: messages the engine consumes in any state.
(define (transport-message? [number : u8]) : bool
  (or
    (= number (cast 2 : u8))
    (= number (cast 3 : u8))
    (= number (cast 4 : u8))))

;: Queue the payload in work for the higher layer. Room was reserved by input-open?.
(define (enqueue! [t : (&mut Transport)] [seq : u32]) : unit
  (if (ring-push! (&mut t.inbound) seq (buf.as-bytes (& t.work)))
    (note! t (PacketReady))
    (fail! t (QueueOverflow))))

;: Dispatch the authenticated payload in work through the policy.
(define (dispatch-payload! [t : (&mut Transport)] [seq : u32] [wrapped : bool]) : unit
  (when
    (policy.discard-next? (& t.policy))
    (match (policy.discard-guessed! (&mut t.policy) wrapped)
      [(DiscardedGuess) unit]
      [_ (fail! t (ProtocolViolation))])
    (return unit))
  (let
    [number : u8 (buf.ref (& t.work) 0)]
    (when
      (and (= number (cast 20 : u8)) t.established (not t.kex-active))
      (unless (begin-rekey! t) (fail! t (ProtocolViolation)) (return unit)))
    (let
      [ctx (policy.context (& t.policy) t.probe)]
      [result
        (codec.decode (buf.as-bytes (& t.work)) (& ctx) (& t.limits.wire))]
      [code : i64
        (match (& result)
          [(PeerDisconnect c _ _) c]
          [_ 0])]
      (match (policy.received!
        (&mut t.policy)
        result
        (buf.as-bytes (& t.work))
        (cast seq : i64)
        wrapped)
        [(Continue) (unless (transport-message? number) (enqueue! t seq))]
        [(SnapshotChanged _) (enqueue! t seq)]
        [(Selected suite)
          (set! t.suite (HaveSuite suite))
          (set! t.await (AwaitInit))
          (note! t (NeedKexInit))]
        [(VerifyReply)
          (load! (&mut t.reply) (buf.as-bytes (& t.work)))
          (set! t.await (AwaitKeys))
          (note! t (NeedKexReply))]
        [(ResetReceive) (set! t.switch-recv-due true)]
        [(DiscardedGuess) unit]
        [(SendUnimplemented rejected)
          (let
            [reply : (Array u8 5)
              (array
                (cast 3 : u8)
                (cast (bit-and (shr rejected 24) 255) : u8)
                (cast (bit-and (shr rejected 16) 255) : u8)
                (cast (bit-and (shr rejected 8) 255) : u8)
                (cast (bit-and rejected 255) : u8))]
            (push-control! t (__tl_bytes-view reply 0 5)))]
        [(Disconnected) (fail! t (PeerDisconnected code))]
        [_ (fail! t (ProtocolViolation))]))))

;: KEXINIT and EXT_INFO allocate connection-lifetime policy state, so they
;: are dispatched outside the rewound per-packet region.
(define (dispatch! [t : (&mut Transport)] [seq : u32] [wrapped : bool]) : unit
  (let
    [number : u8 (buf.ref (& t.work) 0)]
    (if (or (= number (cast 7 : u8)) (= number (cast 20 : u8)))
      (dispatch-payload! t seq wrapped)
      (let
        [mark (arena.mark)]
        (dispatch-payload! t seq wrapped)
        ; Other messages change only flags, queues and preallocated buffers.
        (unsafe
          (rewind-step! mark))))))

;: Authenticate the completed frame into work, dispatch it and wipe work.
(define (receive-packet! [t : (&mut Transport)]) : unit
  (let
    [seq : u32 t.recv-seq]
    [wrapped : bool t.recv-wrapped]
    ; 0 opened, 1 opened with RekeyRequired, 2 authentication failure, 3 hard limit.
    [code : i64
      (match t.recv-keys
        [(ClearRecv)
          (load! (&mut t.work) (wire.packet-reader-payload (& t.reader)))
          0]
        [(OpenRecv state)
          (let
            [exhausted : bool
              (match (gcm.open-usage (& state)).status
                [(Exhausted) true]
                [_ false])]
            [mark (arena.mark)]
            [result : i64
              (match (gcm.open!
                (&mut state)
                seq
                (wire.packet-reader-header (& t.reader))
                (wire.packet-reader-body (& t.reader))
                (wire.packet-reader-tag (& t.reader)))
                [(OpenRejected)
                  (if exhausted
                    3
                    2)]
                [(Opened plain spans status)
                  (load!
                    (&mut t.work)
                    (wire.span-bytes (buf.as-bytes (& plain)) (& spans.payload)))
                  (random.wipe! (buf.as-mut-bytes (&mut plain)))
                  (match status
                    [(RekeyRequired) 1]
                    [_ 0])])]
            ; The payload was copied into work; the opening state keeps no allocation.
            (unsafe
              (rewind-step! mark))
            result)])]
    (cond
      [(= code 2)
        (fail! t (AuthenticationFailed))
        (return unit)]
      [(= code 3)
        (fail! t (HardLimit))
        (return unit)]
      [else unit])
    (when
      (= seq (cast 4294967295 : u32))
      (unless t.recv-switched (set! t.recv-wrapped true)))
    (set! t.recv-seq (advance seq))
    (dispatch! t seq wrapped)
    (random.wipe! (buf.as-mut-bytes (&mut t.work)))
    (set! t.work.len 0)
    (when
      (and (= code 1) (not t.failed) (not t.kex-active))
      (set! t.rekey-wanted true))))

;: Consume unread input up to one identification line or one packet.
(define (step-input! [t : (&mut Transport)]) : unit
  (let
    [n : i64 (- t.in-end t.in-pos)]
    (if t.negotiating
      (match (wire.packet-reader-next!
        (&mut t.reader)
        (buf.bytes-slice-view (buf.as-bytes (& t.inbuf)) t.in-pos n))
        [(SshPacketNeedMore k) (set! t.in-pos (+ t.in-pos k))]
        [(SshPacketComplete k)
          (set! t.in-pos (+ t.in-pos k))
          (receive-packet! t)]
        [(SshPacketFailed _) (fail! t (ProtocolViolation))])
      (match (wire.ident-reader-next!
        (&mut t.ident)
        (buf.bytes-slice-view (buf.as-bytes (& t.inbuf)) t.in-pos n))
        [(SshIdentNeedMore k) (set! t.in-pos (+ t.in-pos k))]
        [(SshIdentBanner k) (set! t.in-pos (+ t.in-pos k))]
        [(SshIdentComplete k)
          (set! t.in-pos (+ t.in-pos k))
          (start-policy! t)]
        [(SshIdentFailed _) (fail! t (ProtocolViolation))]))))

;: Read and write interests blocked during one progress call.
(defstruct Blocked
  (read bool)
  (write bool))

;: One transition: an event to report, or more work.
(defenum Outcome
  (Again)
  (Done Event))

;: Consume the event noted by the last transition.
(define (take-note! [t : (&mut Transport)]) : Event
  (set! t.noted false)
  (match t.note
    [1 (NeedKexInit)]
    [2 (NeedKexReply)]
    [3 (Established)]
    [4 (RekeyDone)]
    [_ (PacketReady)]))

;: Seal when free, then one write attempt, else one input step or read attempt.
(define (step! [t : (&mut Transport)] [b : (&mut Blocked)]) : Outcome
  (when t.noted (return (Done (take-note! t))))
  (prepare-frame! t)
  (when t.failed (return (Done (failed-event t))))
  (let
    [moved : bool false]
    (when
      (and (has-frame? t) (not b.write))
      (if (write-once! t)
        (set! moved true)
        (set! b.write true)))
    (when t.failed (return (Done (failed-event t))))
    (when
      (and (not moved) (not t.switch-recv-due) (input-open? t))
      (cond
        [(< t.in-pos t.in-end)
          (step-input! t)
          (set! moved true)]
        [(not b.read)
          (if (read-once! t)
            (set! moved true)
            (set! b.read true))]
        [else unit]))
    (cond
      [t.failed (Done (failed-event t))]
      [t.noted (Done (take-note! t))]
      [(not moved) (Done (Idle b.read b.write))]
      [else (Again)])))

;: A transport moved through one driving call, and the event it reported.
(defstruct Stepped
  (:cleanup close-stepped)
  (transport Transport (:owned))
  (event Event))

;: Perform at most limits.max-steps transitions and report one event. A
;: failed transport keeps reporting its failure; its stream is already closed.
(define (progress [t : Transport]) : Stepped
  (when
    (and
      (not t.failed)
      (match (& t.link)
        [(Live d) (d.checkpoint d.closer.context)]
        [(Closed) false]))
    (fail! (&mut t) (Canceled)))
  (set! t (settle t))
  (when
    t.failed
    (let
      [e (failed-event (& t))]
      (return (Stepped t e))))
  (let
    [b (Blocked false false)]
    [steps : i64 0]
    [result : Event (Busy)]
    [done : bool false]
    (while (and (not done) (< steps t.limits.max-steps))
      (set! steps (+ steps 1))
      (match (step! (&mut t) (&mut b))
        [(Again) unit]
        [(Done e)
          (set! result e)
          (set! done true)])
      (set! t (settle t))
      (when t.failed (set! result (failed-event (& t))) (set! done true)))
    (Stepped t result)))

;: Supply the exact KEX_ECDH_INIT payload owed after NeedKexInit.
(define (kex-init! [t : (&mut Transport)] [payload : (& bytes)]) : bool
  (unless
    (and
      (not t.failed)
      (match t.await
        [(AwaitInit) true]
        [_ false])
      (> (buf.bytes-length payload) 0)
      (= (buf.bytes-ref payload 0) (cast 30 : u8)))
    (return false))
  (set! t.await (Free))
  (push-control! t payload)
  (not t.failed))

;: Whether the session owner of a rekey equals the first session ID.
(define (same-session? [t : (& Transport)] [s : (& secret.SecretFixed)]) : bool
  (match (secret.fixed-equal (& t.session) s)
    [(SecretCompareOk same) same]
    [(SecretCompareErr _) false]))

;: Supply the verified, trusted exchange output owed after NeedKexReply and
;: queue NEWKEYS. Any other use, or a rekey under a different session ID,
;: poisons the transport.
(define (kex-keys [t : Transport] [keys : KexKeys]) : Transport
  (unless
    (and
      (not t.failed)
      (match t.await
        [(AwaitKeys) true]
        [_ false])
      (match (& keys.seal)
        [(ClientSeal _) true]
        [_ false])
      (match (& keys.open)
        [(ClientOpen _) true]
        [_ false])
      (or (not t.has-session) (same-session? (& t) (& keys.session))))
    (close-kex-keys keys)
    (fail! (&mut t) (KeysRejected))
    (return (settle t)))
  (if t.has-session
    (secret.close-fixed keys.session)
    (begin
      (secret.close-fixed t.session)
      (set! t.session keys.session)
      (set! t.has-session true)))
  (set! t.host-blob keys.host-blob)
  (close-next-seal t.next-seal)
  (set! t.next-seal (NextSealMaterial keys.seal))
  (close-next-open t.next-open)
  (set! t.next-open (NextOpenMaterial keys.open))
  (random.wipe! (buf.as-mut-bytes (&mut t.reply)))
  (set! t.reply.len 0)
  (set! t.await (Free))
  (let
    [newkeys : (Array u8 1) (array (cast 21 : u8))]
    (push-control! (&mut t) (__tl_bytes-view newkeys 0 1)))
  (settle t))

;: Refuse the exchange (failed verification or trust). Terminal.
(define (kex-reject [t : Transport]) : Transport
  (fail! (&mut t) (KeysRejected))
  (settle t))

;: Queue one application payload (SERVICE_REQUEST/ACCEPT or message 50 and up).
(define (send! [t : (&mut Transport)] [payload : (& bytes)]) : Send
  (let
    [n : i64 (buf.bytes-length payload)]
    (unless
      (and
        (not t.failed)
        (> n 0)
        (match (wire.frame-plan (& (wire.SshFrameAesGcm)) n (& t.limits.wire))
          [(SshFramePlanOk _) true]
          [_ false])
        (let
          [number : u8 (buf.bytes-ref payload 0)]
          (or
            (= number (cast 5 : u8))
            (= number (cast 6 : u8))
            (>= number (cast 50 : u8)))))
      (return (Refused)))
    (if (or
      (>= t.app.count t.limits.outbound-packets)
      (> (+ t.app.bytes n) t.limits.outbound-bytes)
      (not (ring-push! (&mut t.app) (cast 0 : u32) payload)))
      (Backpressure)
      (Queued))))

;: Decode method-specific message 60 as PK_OK while the userauth layer has a
;: public-key probe outstanding. Otherwise 60 is answered with UNIMPLEMENTED.
(define (expect-pk-ok! [t : (&mut Transport)] [on : bool]) : unit
  (set! t.probe on))

;: Copy the oldest authenticated packet into out and wipe its queued bytes.
;: out allocates only while its capacity is below the packet length.
(define (take-packet! [t : (&mut Transport)] [out : (&mut buf.ByteBuf)]) : Received
  (ring-pop! (&mut t.inbound) out))

;: The established transport under its first session ID, moved to userauth.
(defstruct Session
  (:cleanup close-session)
  (transport Transport (:owned) (:opaque)))

;: A moved session, or the unchanged transport when not yet established.
(defenum Take
  (:cleanup close-take)
  (:must-use)
  (Handoff Session (:owned))
  (NotReady Transport (:owned)))

;: Move the whole live transport: keys, session ID, sequences, queues, frame
;: in flight, partial frame and unread input, and the live extension owner.
(define (take [t : Transport]) : Take
  (if (and (established? (& t)) (not t.kex-active))
    (Handoff (Session t))
    (NotReady t)))

;: Resume driving the handed-off transport.
(define (resume [s : Session]) : Transport
  s.transport)