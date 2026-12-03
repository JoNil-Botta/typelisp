;# Stateful aes128-gcm@openssh.com packet transform (RFC 5647 sections 6–7).
;# The transport supplies fresh direction-specific KDF material, an exact
;# global sequence, and complete frame spans. After a soft signal it admits
;# only the bounded exchange through NEWKEYS. Fatal process OOM is outside
;# structured cleanup, as in the underlying AEAD.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_aes128_gcm as gcm)
(import stdlib.crypto_secret as secret)
(import stdlib.ssh_wire_core as wire)
(import stdlib.iterator)

;: Successful packet count, encrypted 16-byte blocks, and complete wire bytes.
(defstruct SshVolume
  (packets i64)
  (blocks i64)
  (wire-bytes i64))

;: Independent soft thresholds, absolute ceilings and worst-case old-key exchange charges.
(defstruct SshPolicy
  (soft SshVolume)
  (hard SshVolume)
  (reserve SshVolume))

;: RekeyRequired permits the reserved exchange. Exhausted and Poisoned forbid further packets.
(defenum SshStatus
  (Ready)
  (RekeyRequired)
  (Exhausted)
  (Poisoned))

;: Public accounting and next transport sequence for one direction.
(defstruct SshUsage
  (volume SshVolume)
  (body-bytes i64)
  (sequence u32)
  (status SshStatus))

;: The threshold-crossing packet can overshoot a byte/block trigger. Allow
;: for its largest aligned charge and still leave the negotiated KEX budget.
(define (budget-valid? [soft : i64] [hard : i64] [reserve : i64] [charge : i64]) : bool
  (and
    (> soft 0)
    (> reserve 0)
    (<= reserve hard)
    (<= charge (- hard reserve))
    (<= soft (+ (- (- hard reserve) charge) 1))))

;: Validate RFC limits and configured headroom before taking ownership of a key.
(define (policy-valid? [p : (& SshPolicy)] [frame-cap : i64]) : bool
  (and
    (>= frame-cap 16)
    (<= frame-cap 4294967264)
    (<= p.soft.packets 2147483648)
    (<= p.hard.packets 4294967296)
    (<= p.hard.blocks 4294967296)
    (budget-valid? p.soft.packets p.hard.packets p.reserve.packets 1)
    (budget-valid?
      p.soft.blocks
      p.hard.blocks
      p.reserve.blocks
      (/ frame-cap 16))
    (budget-valid?
      p.soft.wire-bytes
      p.hard.wire-bytes
      p.reserve.wire-bytes
      (+ (* (/ frame-cap 16) 16) 20))))

;: For validated usage and body sizes, check the hard limits without adding to the counters.
(define (room? [used : (& SshVolume)] [hard : (& SshVolume)] [body : i64]) : bool
  (and
    (< used.packets hard.packets)
    (<= (/ body 16) (- hard.blocks used.blocks))
    (<= (+ body 20) (- hard.wire-bytes used.wire-bytes))))

;: Inclusive trigger on successful operations, independent of hard admission.
(define (soft-reached? [used : (& SshVolume)] [soft : (& SshVolume)]) : bool
  (or
    (>= used.packets soft.packets)
    (>= used.blocks soft.blocks)
    (>= used.wire-bytes soft.wire-bytes)))

;: Move the KDF key and IV together. A 12-byte IV uses a variable-size secret owner.
(defstruct SshKeyMaterial
  (:cleanup close-material)
  (key secret.SecretFixed (:owned))
  (iv secret.SecretBytes (:owned)))

;: SSH KDF A (IV) and C (encryption key) for client-to-server traffic.
(defstruct ClientToServer
  (:cleanup close-client-to-server)
  (material SshKeyMaterial (:owned)))

;: SSH KDF B (IV) and D (encryption key) for server-to-client traffic.
(defstruct ServerToClient
  (:cleanup close-server-to-client)
  (material SshKeyMaterial (:owned)))

;: Select the outgoing KDF direction by local transport role.
(defenum SshSealMaterial
  (:cleanup close-seal-material)
  (ClientSeal ClientToServer (:owned))
  (ServerSeal ServerToClient (:owned)))

;: Select the incoming KDF direction by local transport role.
(defenum SshOpenMaterial
  (:cleanup close-open-material)
  (ClientOpen ServerToClient (:owned))
  (ServerOpen ClientToServer (:owned)))

;: Private fields keep the context, IV, usage and validated limits together for their full lifetime.
(defstruct SshDirection
  (:cleanup close-direction)
  (key gcm.GcmKey (:owned) (:opaque))
  (iv secret.SecretBytes (:owned) (:opaque))
  (policy SshPolicy (:opaque))
  (cap i64 (:opaque))
  (usage SshUsage (:opaque))
  (client? bool (:opaque)))

;; Neither direction exports a structural equality hook. Built-in = and !=
;; accept matching by-value types, including opaque-field cleanup owners.
;; For these memory-class states they compare operand addresses (which can
;; include temporaries), without reading key or IV bytes for comparison.
;; Aggregate-level opacity would also prevent callers from owning the state.
;: Move-only outbound owner. A mutable borrow serializes packet invocations.
(defstruct SshSealState
  (:cleanup close-seal)
  (direction SshDirection (:owned) (:opaque)))

;: Move-only inbound owner. Failure on a complete frame terminates this direction.
(defstruct SshOpenState
  (:cleanup close-open)
  (direction SshDirection (:owned) (:opaque)))

;: Shared construction result owns the installed key and IV on success.
(defenum SshDirectionResult
  (:cleanup close-direction-result)
  (:must-use)
  (DirectionOk SshDirection (:owned))
  (InvalidDirection))

;: A newly installed send direction, or rejected key, IV, or limits.
(defenum SshSealStateResult
  (:cleanup close-seal-result)
  (:must-use)
  (SealStateOk SshSealState (:owned))
  (InvalidSealState))

;: A newly installed receive direction, or rejected key, IV, or limits.
(defenum SshOpenStateResult
  (:cleanup close-open-result)
  (:must-use)
  (OpenStateOk SshOpenState (:owned))
  (InvalidOpenState))

;: Invocations available strictly after the current one. This fits even at counter zero.
(unsafe
  (define (invocations-after-current [iv : (Ptr u8)]) : u64
    (let
      [counter : u64 (cast 0 : u64)]
      (for [i (iterator.range 4 12)]
        (set!
          counter
          (bit-or
            (shl counter 8)
            (cast
              (unsafe
                (ptr-read (ptr-offset iv i)))
              : u64))))
      (bit-not counter))))

;: Validate and install fresh KDF material. Clean both inputs on failure.
(define (new-direction
  [material : SshKeyMaterial]
  [client? : bool]
  [sequence : u32]
  [p : SshPolicy]
  [limits : (& wire.SshWireLimits)]) : SshDirectionResult
  (if (and
    (wire.limits-valid? limits)
    (policy-valid? (& p) limits.max-packet-length)
    (= (secret.bytes-length (& material.iv)) 12))
    (match (unsafe
      (secret.bytes-read-pointer (& material.iv) 0 12))
      [(SecretReadErr _)
        (close-material material)
        (InvalidDirection)]
      [(SecretReadOk iv)
        (let
          [after : u64
            (unsafe
              (invocations-after-current iv))]
          [reserve : u64 (cast p.reserve.packets : u64)]
          ; Policy validation guarantees reserve >= 1. Count the current IV
          ; by subtracting one from the requirement, never by adding to after.
          (if (< after (- reserve (cast 1 : u64)))
            (begin
              (close-material material)
              (InvalidDirection))
            (match (gcm.new material.key)
              [(GcmKeyOk context)
                (DirectionOk
                  (SshDirection
                    context
                    material.iv
                    p
                    limits.max-packet-length
                    (SshUsage
                      (SshVolume 0 0 0)
                      0
                      sequence
                      (if (< after reserve)
                        (RekeyRequired)
                        (Ready)))
                    client?))]
              [(GcmKeyErr _)
                (secret.close-bytes material.iv)
                (InvalidDirection)])))])
    (begin
      (close-material material)
      (InvalidDirection))))

;: Install local send material with the transport-selected first sequence number.
(define (new-seal
  [input : SshSealMaterial]
  [seq : u32]
  [policy : SshPolicy]
  [limits : (& wire.SshWireLimits)]) : SshSealStateResult
  (match (match input
    [(ClientSeal k) (new-direction k.material true seq policy limits)]
    [(ServerSeal k) (new-direction k.material false seq policy limits)])
    [(DirectionOk d) (SealStateOk (SshSealState d))]
    [(InvalidDirection) (InvalidSealState)]))

;: Install peer send material with the transport-selected first sequence number.
(define (new-open
  [input : SshOpenMaterial]
  [seq : u32]
  [policy : SshPolicy]
  [limits : (& wire.SshWireLimits)]) : SshOpenStateResult
  (match (match input
    [(ClientOpen k) (new-direction k.material true seq policy limits)]
    [(ServerOpen k) (new-direction k.material false seq policy limits)])
    [(DirectionOk d) (OpenStateOk (SshOpenState d))]
    [(InvalidDirection) (InvalidOpenState)]))

;: Borrow the public counters and rekey status without reserving a send nonce.
(define (seal-usage [state : (& SshSealState)]) : (& SshUsage)
  (& state.direction.usage))

;: Borrow the public counters and rekey status without reserving a receive nonce.
(define (open-usage [state : (& SshOpenState)]) : (& SshUsage)
  (& state.direction.usage))

;: Preflight exact clear header, body length, sequence and remaining per-key budget.
(define (admit?
  [d : (& SshDirection)]
  [sequence : u32]
  [aad : (& a bytes)]
  [n : i64]) : bool
  (and
    (match d.usage.status
      [(Ready) true]
      [(RekeyRequired) true]
      [_ false])
    (= sequence d.usage.sequence)
    (= (buf.bytes-length aad) wire.frame-header-length)
    (= (wire.read-be aad 0 4) n)
    (>= n 16)
    (<= n d.cap)
    (wire.packet-length-aligned? (& (wire.SshFrameAesGcm)) n)
    (room? (& d.usage.volume) (& d.policy.hard) n)))

;: Erase the adapter's 12-byte invocation scratch following the synchronous AEAD call.
(unsafe
  (define (wipe-nonce! [p : (MutPtr gcm.GcmNonce)]) : unit
    (let
      [words : (MutPtr u32)
        (unsafe
          (ptr-cast p : (MutPtr u32)))]
      (for [i (iterator.range 0 3)]
        (unsafe
          (volatile-store! (ptr-offset words i) (cast 0 : u32)))))))

;: Commit after GCM, including the last unique invocation. The low eight
;: bytes advance big-endian without ever writing a wrapped invocation.
(unsafe
  (define (commit! [d : (&mut SshDirection)] [iv : (MutPtr u8)] [n : i64]) : SshStatus
    (let
      [used : SshVolume
        (SshVolume
          (+ d.usage.volume.packets 1)
          (+ d.usage.volume.blocks (/ n 16))
          (+ d.usage.volume.wire-bytes (+ n 20)))]
      [i : i64 11]
      (while (and
        (>= i 4)
        (=
          (unsafe
            (ptr-read (ptr-offset iv i)))
          (cast 255 : u8)))
        (set! i (- i 1)))
      (unless
        (< i 4)
        (unsafe
          (ptr-write!
            (ptr-offset iv i)
            (+ (ptr-read (ptr-offset iv i)) (cast 1 : u8))))
        (for [j (iterator.range (+ i 1) 12)]
          (unsafe
            (ptr-write! (ptr-offset iv j) (cast 0 : u8)))))
      (let
        [status : SshStatus
          (cond
            [(or (< i 4) (not (room? (& used) (& d.policy.hard) 16)))
              (Exhausted)]
            [(or
                (<
                  (unsafe
                    (invocations-after-current (ptr-cast iv : (Ptr u8))))
                  (cast d.policy.reserve.packets : u64))
                (soft-reached? (& used) (& d.policy.soft)))
              (RekeyRequired)]
            [else (Ready)])]
        (set!
          d.usage
          (SshUsage
            used
            (* used.blocks 16)
            (+ d.usage.sequence (cast 1 : u32))
            status))
        status))))

;: Pure send admission query for a proposed frame. Does not reserve its IV.
(define (can-seal?
  [s : (& SshSealState)]
  [seq : u32]
  [aad : (& a bytes)]
  [body-length : i64]) : bool
  (admit? (& s.direction) seq aad body-length))

;: Fresh immutable segments for the stream's partial-write cursor.
(defstruct SshProtectedPacket
  (header buf.ByteBuf (:opaque))
  (ciphertext buf.ByteBuf (:opaque))
  (tag buf.ByteBuf (:opaque))
  (wire-length i64 (:opaque)))

;: Borrow the four unchanged length bytes authenticated by GCM.
(define (header [p : (& p SshProtectedPacket)]) : (& p bytes)
  (buf.as-bytes (& p.header)))

;: Borrow only the encrypted body.
(define (ciphertext [p : (& p SshProtectedPacket)]) : (& p bytes)
  (buf.as-bytes (& p.ciphertext)))

;: Borrow the full authenticator that follows the ciphertext.
(define (tag [p : (& p SshProtectedPacket)]) : (& p bytes)
  (buf.as-bytes (& p.tag)))

;: Total bytes across the three immutable wire segments.
(define (wire-length [p : (& SshProtectedPacket)]) : i64
  p.wire-length)

;: Fresh wire segments and committed key status, or no output.
(defenum SshSealResult
  (:must-use)
  (Sealed SshProtectedPacket SshStatus)
  (SealRejected))

;: Authenticated body owner, validated spans into that owner, and committed key status.
(defenum SshOpenResult
  (:must-use)
  (Opened buf.ByteBuf wire.SshPacketBody SshStatus)
  (OpenRejected))

;: Seal the header and body spans from wire.encode-frame. Local preflight errors are retryable.
(define (seal!
  [state : (&mut SshSealState)]
  [seq : u32]
  [aad : (& aad bytes)]
  [body : (& body bytes)]) : SshSealResult
  (let
    [n : i64 (buf.bytes-length body)]
    (unless (admit? (& state.direction) seq aad n) (return (SealRejected)))
    (match (wire.open-plain-body body 4)
      [(SshBodyErr _) (return (SealRejected))]
      [_ unit])
    (let
      [h : buf.ByteBuf (buf.from-bytes aad)]
      [t : buf.ByteBuf (buf.with-capacity 16)]
      (match (unsafe
        (secret.bytes-write-pointer (&mut state.direction.iv) 0 12))
        [(SecretWriteOk iv)
          (let
            [nonce : gcm.GcmNonce
              (unsafe
                (ptr-read (ptr-cast iv : (Ptr gcm.GcmNonce))))]
            [result : gcm.GcmSealResult
              (gcm.seal (& state.direction.key) (& nonce) aad body)]
            (unsafe
              (wipe-nonce! (ptr-addr-of nonce)))
            (match result
              [(GcmSealOk output)
                (for [i (iterator.range 0 16)]
                  (set! t (buf.push t (array-ref output.tag.octets i))))
                (let
                  [status : SshStatus
                    (unsafe
                      (commit! (&mut state.direction) iv n))]
                  (Sealed
                    (SshProtectedPacket h output.ciphertext t (+ n 20))
                    status))]
              [(GcmSealErr _)
                (set! state.direction.usage.status (Poisoned))
                (SealRejected)]))]
        [(SecretWriteErr _)
          (set! state.direction.usage.status (Poisoned))
          (SealRejected)]))))

;: Every complete candidate is terminal on failure. Mark the state poisoned
;: before authentication so only a fully validated success can re-enable it.
(define (open!
  [state : (&mut SshOpenState)]
  [seq : u32]
  [aad : (& aad bytes)]
  [body : (& body bytes)]
  [auth : (& auth bytes)]) : SshOpenResult
  (let
    [n : i64 (buf.bytes-length body)]
    [allowed : bool (admit? (& state.direction) seq aad n)]
    (set! state.direction.usage.status (Poisoned))
    (unless allowed (return (OpenRejected)))
    (match (gcm.tag-from-bytes auth)
      [(GcmTagErr _) (OpenRejected)]
      [(GcmTagOk expected)
        (match (unsafe
          (secret.bytes-write-pointer (&mut state.direction.iv) 0 12))
          [(SecretWriteErr _) (OpenRejected)]
          [(SecretWriteOk iv)
            (let
              [nonce : gcm.GcmNonce
                (unsafe
                  (ptr-read (ptr-cast iv : (Ptr gcm.GcmNonce))))]
              [result : gcm.GcmOpenResult
                (gcm.open
                  (& state.direction.key)
                  (& nonce)
                  aad
                  body
                  (& expected))]
              (unsafe
                (wipe-nonce! (ptr-addr-of nonce)))
              (match result
                [(GcmOpenErr _) (OpenRejected)]
                [(GcmOpenOk plain)
                  (match (wire.open-plain-body (buf.as-bytes (& plain)) 4)
                    [(SshBodyErr _)
                      (unsafe
                        (secret.wipe-words!
                          (ptr-cast
                            (buf.bytes-mut-data (buf.as-mut-bytes (&mut plain)))
                            : (MutPtr u64))
                          (/ n 8)))
                      (OpenRejected)]
                    [(SshBodyOk spans)
                      (let
                        [status : SshStatus
                          (unsafe
                            (commit! (&mut state.direction) iv n))]
                        (Opened plain spans status))])]))])])))

;: The caller selects the legacy successor or strict-KEX zero after NEWKEYS.
(defstruct SealHandoff
  (:cleanup close-seal-handoff)
  (old SshSealState (:owned))
  (fresh SshSealMaterial (:owned)))

;: Retire an inbound direction and transfer fresh peer KDF material.
(defstruct OpenHandoff
  (:cleanup close-open-handoff)
  (old SshOpenState (:owned))
  (fresh SshOpenMaterial (:owned)))

;: Transport may preserve or strictly reset the sequence, but its local role
;: cannot change during key exchange. A poisoned connection cannot rekey.
(define (handoff-valid? [old : (& SshDirection)] [client? : bool] [seq : u32]) : bool
  (and
    (= old.client? client?)
    (or (= seq old.usage.sequence) (= seq (cast 0 : u32)))
    (match old.usage.status
      [(Poisoned) false]
      [_ true])))

;: Consume the old send owner and install its successor after sending NEWKEYS.
(define (rekey-seal
  [input : SealHandoff]
  [seq : u32]
  [p : SshPolicy]
  [limits : (& wire.SshWireLimits)]) : SshSealStateResult
  (let
    [allowed : bool
      (handoff-valid?
        (& input.old.direction)
        (match (& input.fresh)
          [(ClientSeal _) true]
          [_ false])
        seq)]
    (close-seal input.old)
    (if allowed
      (new-seal input.fresh seq p limits)
      (begin
        (close-seal-material input.fresh)
        (InvalidSealState)))))

;: Consume the old receive owner and install its successor after authenticating NEWKEYS.
(define (rekey-open
  [input : OpenHandoff]
  [seq : u32]
  [p : SshPolicy]
  [limits : (& wire.SshWireLimits)]) : SshOpenStateResult
  (let
    [allowed : bool
      (handoff-valid?
        (& input.old.direction)
        (match (& input.fresh)
          [(ClientOpen _) true]
          [_ false])
        seq)]
    (close-open input.old)
    (if allowed
      (new-open input.fresh seq p limits)
      (begin
        (close-open-material input.fresh)
        (InvalidOpenState)))))