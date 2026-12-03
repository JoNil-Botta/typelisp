;# TLS 1.3 AES-128-GCM protected records (RFC 9846 sections 4.7.3 and 5).
;#
;# Install a fresh schedule handoff once per direction. Each direction starts
;# at sequence and generation zero. The caller owns handshake
;# legality, transport acknowledgements, and connection closure on fatal input.
;# The reader reuses one bounded plaintext buffer across records and updates.
;# Both directions reclaim temporary crypto workspace on each call.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_aes128_gcm as gcm)
(import stdlib.crypto_hkdf_sha256 as hkdf)
(import stdlib.crypto_secret as secret)
(import stdlib.net.tls_wire as wire)
(import stdlib.string)
(import stdlib.tls_schedule as schedule)

;: Suite limits include the inner type byte, and for ciphertext the full tag.
(define (max-inner-length) : i64
  16385)

;: Full AES-GCM authenticator length in bytes.
(define (tag-length) : i64
  16)

;: Successful records allowed per sending key, including a KeyUpdate record.
(define (send-record-limit) : u64
  (cast 16777216 : u64))

;: Last permitted local sending generation.
(define (send-generation-limit) : u64
  (cast 281474976710655 : u64))

;: Final nonce sequence before a read direction must update or close.
(define (last-sequence) : u64
  (cast 18446744073709551615 : u64))

;: Local operation failures. On receive, alerts are reported separately.
(defenum TlsRecordError
  (InvalidLimit)
  (InvalidInnerLength)
  (OutputTooSmall i64)
  (InvalidInnerType)
  (InvalidKeyUpdate)
  (InvalidAcknowledgement)
  (UpdateRequired)
  (WriteGenerationExhausted)
  (UpdateUnavailable)
  (RecordSealFailed)
  (RecordScheduleError schedule.TlsScheduleError)
  (RecordSecretError secret.SecretError)
  (RecordGcmError gcm.GcmError))

;: Handshake traffic cannot perform KeyUpdate.
(defenum RecordTraffic
  (:cleanup close-record-traffic)
  (HandshakeTraffic)
  (ApplicationTraffic schedule.TlsApplicationTraffic (:owned)))

;: Private key/IV, optional successor source, and independent counters.
(defstruct RecordEpoch
  (:cleanup close-record-epoch)
  (key gcm.GcmKey (:owned) (:opaque))
  (iv hkdf.HkdfSha256Okm (:owned) (:opaque))
  (traffic RecordTraffic (:owned) (:opaque))
  (limit i64 (:opaque))
  (generation u64 (:opaque)))

;: Internal installation or staging result, owning its successful epoch.
(defenum RecordEpochResult
  (:cleanup close-record-epoch-result)
  (:must-use)
  (EpochReady RecordEpoch (:owned))
  (EpochFailed TlsRecordError))

;: A sender owns its current epoch exclusively.
(defstruct TlsWriteEpoch
  (:cleanup close-write)
  (epoch RecordEpoch (:owned) (:opaque))
  (sequence u64 (:opaque)))

;: Position in the authenticated handshake stream. During the four header
;: bytes, remaining accumulates the big-endian u24 body length. After the
;: header it counts body bytes still to skip. Zero header bytes starts a frame.
(defstruct RecordHandshakeCursor
  (header-bytes i64)
  (kind i64)
  (remaining i64))

;: Each receive operation moves the epoch and its framing position together.
(defstruct TlsReadEpoch
  (:cleanup close-read)
  (epoch RecordEpoch (:owned) (:opaque))
  (plaintext buf.ByteBuf (:opaque))
  (sequence u64 (:opaque))
  (exhausted bool (:opaque))
  (handshake RecordHandshakeCursor (:opaque)))

;: An ordinary authenticated event owns its plaintext and read epoch.
;: Continue after processing its content, or close to retire the epoch.
(defstruct TlsRecordEvent
  (:cleanup close-event)
  (receiver TlsReadEpoch (:owned) (:opaque))
  (content-type i64 (:opaque))
  (content-length i64 (:opaque))
  (sequence u64 (:opaque)))

;: A complete, decoded KeyUpdate owns the record that finished the message.
;: Consuming this owner can only rotate or close its read epoch.
(defstruct TlsPeerKeyUpdate
  (:cleanup close-peer-key-update)
  (event TlsRecordEvent (:owned) (:opaque))
  (request i64 (:opaque)))

;: A sender installation result owns the epoch on success.
(defenum TlsWriteResult
  (:cleanup close-write-result)
  (:must-use)
  (WriteReady TlsWriteEpoch (:owned))
  (WriteFailed TlsRecordError))

;: A receiver installation result owns the epoch on success.
(defenum TlsReadResult
  (:cleanup close-read-result)
  (:must-use)
  (ReadReady TlsReadEpoch (:owned))
  (ReadFailed TlsRecordError))

;: One complete TLSCiphertext, including its five-byte header.
(defenum TlsProtectResult
  (:must-use)
  (Protected buf.ByteBuf)
  (ProtectFailed TlsRecordError))

;: Receive has either an authenticated event or a fatal TLS alert.
;: An alert retires the read epoch before returning.
(defenum TlsUnprotectResult
  (:cleanup close-unprotect-result)
  (:must-use)
  (Authenticated TlsRecordEvent (:owned))
  (AuthenticatedKeyUpdate TlsPeerKeyUpdate (:owned))
  (ReceiveAlert i64))

;: A checked peer update owns the new epoch, or retires it with an alert.
(defenum TlsAcceptUpdateResult
  (:cleanup close-accept-update-result)
  (:must-use)
  (PeerUpdated TlsReadEpoch (:owned))
  (PeerUpdateAlert i64))

;: Transport gets a borrowed view of the unacknowledged ciphertext.
;: Dropping this owner closes both generations.
(defstruct TlsPendingUpdate
  (:cleanup cancel-key-update)
  (old TlsWriteEpoch (:owned) (:opaque))
  (next TlsWriteEpoch (:owned) (:opaque))
  (record buf.ByteBuf (:opaque))
  (acknowledged i64 (:opaque)))

;: An ignored response or a local rejection returns the original writer.
(defenum TlsBeginUpdateResult
  (:cleanup close-begin-update-result)
  (:must-use)
  (UpdatePending TlsPendingUpdate (:owned))
  (UpdateIgnored TlsWriteEpoch (:owned))
  (UpdateRejected TlsRecordError TlsWriteEpoch (:owned))
  (UpdateClosed TlsRecordError))

;: An incomplete transport acknowledgement leaves the exact pending bytes.
(defenum TlsCommitUpdateResult
  (:cleanup close-commit-update-result)
  (:must-use)
  (UpdateCommitted TlsWriteEpoch (:owned))
  (UpdateIncomplete TlsPendingUpdate (:owned)))

;: A local operation status with no output on rejection.
(defenum TlsRecordStatus
  (:must-use)
  (RecordOk)
  (RecordRejected TlsRecordError))

;: These transfer the cleanup obligation at the caller's move site.
(defstruct HandshakeInput
  (:cleanup close-handshake-input)
  (handoff schedule.TlsHandshakeRecordKeys (:owned)))

;: One application traffic owner transferred to a record constructor.
(defstruct ApplicationInput
  (:cleanup close-application-input)
  (traffic schedule.TlsApplicationTraffic (:owned)))

;: One receiving epoch transferred into record authentication.
(defstruct ReadInput
  (:cleanup close-read-input)
  (state TlsReadEpoch (:owned)))

;: One authenticated event transferred into a receive transition.
(defstruct EventInput
  (:cleanup close-event-input)
  (event TlsRecordEvent (:owned)))

;: Transfer the checked update owner at the caller's move site.
(defstruct PeerUpdateInput
  (:cleanup close-peer-update-input)
  (update TlsPeerKeyUpdate (:owned)))

;: One sending epoch transferred into a pending KeyUpdate.
(defstruct WriteInput
  (:cleanup close-write-input)
  (state TlsWriteEpoch (:owned)))

;: One pending update transferred to the commit operation.
(defstruct PendingInput
  (:cleanup close-pending-input)
  (pending TlsPendingUpdate (:owned)))

;: Check the configured limit for the full encoded inner plaintext.
(define (valid-limit? [limit : i64]) : bool
  (and (>= limit 1) (<= limit (max-inner-length))))

(unsafe
  (define (install-gcm-key [key : secret.SecretReadResult]) : gcm.GcmKeyResult
    (match key
      [(SecretReadErr error) (gcm.GcmKeyErr (gcm.GcmSecret error))]
      [(SecretReadOk source)
        (let
          [raw : secret.SecretFixed (secret.fixed-zero (secret.Secret16))]
          (match (unsafe
            (secret.fixed-write-pointer (&mut raw) 0 16))
            [(SecretWriteErr error)
              (secret.close-fixed raw)
              (gcm.GcmKeyErr (gcm.GcmSecret error))]
            [(SecretWriteOk destination)
              (unsafe
                (string.str-copy-bytes-into source destination 0 16))
              (gcm.new raw)]))])))

(unsafe
  (define (install-epoch
    [keys : schedule.TlsTrafficKeys]
    [traffic : RecordTraffic]
    [limit : i64]
    [generation : u64]) : RecordEpochResult
    (unless
      (valid-limit? limit)
      (schedule.close-traffic-keys keys)
      (close-record-traffic traffic)
      (return (EpochFailed (InvalidLimit))))
    (match (unsafe
      (schedule.traffic-iv-pointer (& keys)))
      [(SecretReadErr error)
        (schedule.close-traffic-keys keys)
        (close-record-traffic traffic)
        (EpochFailed (RecordSecretError error))]
      [(SecretReadOk _)
        (match (unsafe
          (install-gcm-key (schedule.traffic-key-pointer (& keys))))
          [(GcmKeyErr error)
            (schedule.close-traffic-keys keys)
            (close-record-traffic traffic)
            (EpochFailed (RecordGcmError error))]
          [(GcmKeyOk context)
            (EpochReady
              (RecordEpoch
                context
                (unsafe
                  (schedule.take-traffic-iv keys))
                traffic
                limit
                generation))])])))

(unsafe
  (define (install-application
    [traffic : schedule.TlsApplicationTraffic]
    [limit : i64]
    [generation : u64]) : RecordEpochResult
    (unless
      (valid-limit? limit)
      (schedule.close-application-traffic traffic)
      (return (EpochFailed (InvalidLimit))))
    (match (schedule.application-keys (& traffic))
      [(ErrKeys error)
        (schedule.close-application-traffic traffic)
        (EpochFailed (RecordScheduleError error))]
      [(OkKeys keys)
        (unsafe
          (install-epoch keys (ApplicationTraffic traffic) limit generation))])))

(unsafe
  (define (stage-epoch [epoch : (& RecordEpoch)] [generation : u64]) : RecordEpochResult
    (match (& epoch.traffic)
      [(HandshakeTraffic) (EpochFailed (UpdateUnavailable))]
      [(ApplicationTraffic traffic)
        (match (unsafe
          (schedule.stage-traffic-update traffic))
          [(StageTrafficFailed error) (EpochFailed (RecordScheduleError error))]
          [(StagedTraffic next)
            (unsafe
              (install-application next epoch.limit generation))])])))

;: Wrap an installed epoch as a sender at sequence zero.
(define (write-result [result : RecordEpochResult]) : TlsWriteResult
  (match result
    [(EpochReady epoch) (WriteReady (TlsWriteEpoch epoch (cast 0 : u64)))]
    [(EpochFailed error) (WriteFailed error)]))

;: Wrap an installed epoch as a receiver with a reusable plaintext buffer.
(define (read-result [result : RecordEpochResult]) : TlsReadResult
  (match result
    [(EpochReady epoch)
      (let
        [plaintext : buf.ByteBuf (buf.with-capacity epoch.limit)]
        (ReadReady
          (TlsReadEpoch
            epoch
            plaintext
            (cast 0 : u64)
            false
            (RecordHandshakeCursor 0 0 0))))]
    [(EpochFailed error) (ReadFailed error)]))

;: Consume a one-time schedule handoff for a handshake sender.
(define (write-handshake-input [input : HandshakeInput] [limit : i64]) : TlsWriteResult
  (write-result
    (unsafe
      (install-epoch
        (schedule.open-handshake-record-keys input.handoff)
        (HandshakeTraffic)
        limit
        (cast 0 : u64)))))

;: Install a handshake sender, consuming its one-time schedule handoff.
(defmacro (write-handshake [handoff : Expr] [limit : Expr]) : TlsWriteResult
  `(write-handshake-input (HandshakeInput ,handoff) ,limit))

;: Consume a one-time schedule handoff for a handshake receiver.
(define (read-handshake-input [input : HandshakeInput] [limit : i64]) : TlsReadResult
  (read-result
    (unsafe
      (install-epoch
        (schedule.open-handshake-record-keys input.handoff)
        (HandshakeTraffic)
        limit
        (cast 0 : u64)))))

;: Install a handshake receiver, consuming its one-time schedule handoff.
(defmacro (read-handshake [handoff : Expr] [limit : Expr]) : TlsReadResult
  `(read-handshake-input (HandshakeInput ,handoff) ,limit))

;: Consume one direction's application traffic secret for a sender.
(define (write-application-input [input : ApplicationInput] [limit : i64]) : TlsWriteResult
  (write-result
    (unsafe
      (install-application input.traffic limit (cast 0 : u64)))))

;: Install a generation-zero application sender, consuming its traffic secret.
(defmacro (write-application [traffic : Expr] [limit : Expr]) : TlsWriteResult
  `(write-application-input (ApplicationInput ,traffic) ,limit))

;: Consume one direction's application traffic secret for a receiver.
(define (read-application-input [input : ApplicationInput] [limit : i64]) : TlsReadResult
  (read-result
    (unsafe
      (install-application input.traffic limit (cast 0 : u64)))))

;: Install a generation-zero application receiver, consuming its traffic secret.
(defmacro (read-application [traffic : Expr] [limit : Expr]) : TlsReadResult
  `(read-application-input (ApplicationInput ,traffic) ,limit))

;: Return the current generation of a live writer.
(define (write-generation [state : (& TlsWriteEpoch)]) : u64
  state.epoch.generation)

;: Includes the slot needed to send a KeyUpdate. Rekey before the budget
;: reaches zero if the caller intends to continue sending.
(define (write-records-remaining [state : (& TlsWriteEpoch)]) : u64
  (- (send-record-limit) state.sequence))

;: Return the generation that authenticated this event.
(define (event-generation [event : (& TlsRecordEvent)]) : u64
  event.receiver.epoch.generation)

;: Return the sequence used to authenticate this event.
(define (event-sequence [event : (& TlsRecordEvent)]) : u64
  event.sequence)

;: Return the authenticated inner content type.
(define (event-type [event : (& TlsRecordEvent)]) : i64
  event.content-type)

;: Borrow the authenticated content until the event is consumed.
(define (event-content [event : (& TlsRecordEvent)]) : (& bytes)
  (buf.bytes-slice-view
    (buf.as-bytes (& event.receiver.plaintext))
    0
    event.content-length))

;: Check the allowed protected content types and the empty-content rule.
(define (inner-type-valid? [content-type : i64] [content-length : i64]) : bool
  (or
    (= content-type wire.content-type-application-data)
    (and
      (> content-length 0)
      (or
        (= content-type wire.content-type-handshake)
        (= content-type wire.content-type-alert)))))

;: Encode the canonical header for a checked encrypted fragment length.
(define (record-header [length : i64]) : (Array u8 5)
  (array
    (cast wire.content-type-application-data : u8)
    3
    3
    (cast (shr length 8) : u8)
    (cast length : u8)))

;: Overwrite scratch with volatile whole words. A short tail overlaps the
;: last word. Sub-word buffers use the runtime raw-copy primitive.
(unsafe
  (define (wipe-bytes! [data : (MutPtr u8)] [length : i64]) : unit
    (if (< length 4)
      (let
        [zeros : (Array u8 4) (make-array u8 4)]
        (unsafe
          (string.str-copy-bytes-into
            (ptr-cast (ptr-addr-of zeros) : (Ptr u8))
            data
            0
            length)))
      (let
        [index : i64 0]
        (while (<= index (- length 4))
          (unsafe
            (volatile-store!
              (ptr-cast (ptr-offset data index) : (MutPtr u32))
              (cast 0 : u32)))
          (set! index (+ index 4)))
        (when
          (< index length)
          (unsafe
            (volatile-store!
              (ptr-cast (ptr-offset data (- length 4)) : (MutPtr u32))
              (cast 0 : u32))))))))

;: Retire every plaintext byte written into the reusable receive buffer.
(define (clear-plaintext! [plaintext : (&mut buf.ByteBuf)]) : unit
  (when
    (> plaintext.len 0)
    (unsafe
      (wipe-bytes!
        (buf.bytes-mut-data (buf.as-mut-bytes plaintext))
        plaintext.len))
    (set! plaintext.len 0)))

(unsafe
  (define (fill-nonce!
    [nonce : (&mut gcm.GcmNonce)]
    [iv : (Ptr u8)]
    [sequence : u64]) : unit
    (let
      [index : i64 0]
      (while (< index 12)
        (let
          [mask : u8
            (if (< index 4)
              (cast 0 : u8)
              (cast (shr sequence (cast (* (- 11 index) 8) : u64)) : u8))]
          (set!
            (array-ref nonce.octets index)
            (bit-xor
              (unsafe
                (ptr-read (ptr-offset iv index)))
              mask)))
        (set! index (+ index 1))))))

(unsafe
  (define (seal-record!
    [epoch : (& RecordEpoch)]
    [sequence : u64]
    [content-type : i64]
    [content : (& bytes)]
    [padding : i64]
    [output : (&mut buf.ByteBuf)]) : TlsRecordStatus
    (let
      [content-length : i64 (buf.bytes-length content)]
      [length : i64 (+ (+ content-length 1) padding)]
      [combined : i64 (+ length (tag-length))]
      [header : (Array u8 5) (record-header combined)]
      [aad : (& header bytes) (__tl_bytes-view header 0 5)]
      [iv : (Ptr u8)
        (match (unsafe
          (hkdf.okm-read-pointer (& epoch.iv) 0 12))
          [(SecretReadOk pointer) pointer]
          [(SecretReadErr error)
            (return (RecordRejected (RecordSecretError error)))])]
      (if (with-arena
        scratch
        (let
          [inner : buf.ByteBuf (buf.with-capacity length)]
          [nonce : gcm.GcmNonce (gcm.GcmNonce (make-array u8 12))]
          ;; with-capacity starts with zeroed slots, including the padding.
          (set! inner.len length)
          (unsafe
            (let
              [data : (MutPtr u8)
                (buf.bytes-mut-data (buf.as-mut-bytes (&mut inner)))]
              (string.str-copy-bytes-into
                (buf.bytes-data content)
                data
                0
                content-length)
              (ptr-write!
                (ptr-offset data content-length)
                (cast content-type : u8))))
          (unsafe
            (fill-nonce! (&mut nonce) iv sequence))
          (let
            [sealed : gcm.GcmSealResult
              (gcm.seal (& epoch.key) (& nonce) aad (buf.as-bytes (& inner)))]
            (unsafe
              (wipe-bytes! (__tl_array-data inner.slots) length)
              (wipe-bytes!
                (ptr-cast (ptr-addr-of nonce.octets) : (MutPtr u8))
                12))
            (match sealed
              [(GcmSealErr _) false]
              [(GcmSealOk body)
                (let
                  [destination : (MutPtr u8)
                    (unsafe
                      (__tl_array-data output.slots))]
                  (unsafe
                    (string.str-copy-bytes-into
                      (buf.bytes-data aad)
                      destination
                      0
                      5)
                    (string.str-copy-bytes-into
                      (buf.bytes-data (buf.as-bytes (& body.ciphertext)))
                      destination
                      5
                      length)
                    (string.str-copy-bytes-into
                      (ptr-cast (ptr-addr-of body.tag.octets) : (Ptr u8))
                      destination
                      (+ 5 length)
                      (tag-length)))
                  (set! output.len (+ 5 combined))
                  true)]))))
        (RecordOk)
        (RecordRejected (RecordSealFailed))))))

;: Local validation is subtraction-based so even an arbitrary signed padding
;: request cannot overflow or allocate before failing.
(define (protect-preflight
  [state : (& TlsWriteEpoch)]
  [content-type : i64]
  [length : i64]
  [padding : i64]) : TlsRecordStatus
  (cond
    [(>= state.sequence (send-record-limit)) (RecordRejected (UpdateRequired))]
    [(not (inner-type-valid? content-type length))
      (RecordRejected (InvalidInnerType))]
    [(or
        (< length 0)
        (>= length state.epoch.limit)
        (< padding 0)
        (> padding (- (- state.epoch.limit length) 1)))
      (RecordRejected (InvalidInnerLength))]
    [else (RecordOk)]))

(unsafe
  (define (protect-preflighted!
    [state : (&mut TlsWriteEpoch)]
    [content-type : i64]
    [content : (& bytes)]
    [padding : i64]
    [output : (&mut buf.ByteBuf)]) : TlsRecordStatus
    (match (unsafe
      (seal-record!
        (& state.epoch)
        state.sequence
        content-type
        content
        padding
        output))
      [(RecordOk)
        (set! state.sequence (+ state.sequence (cast 1 : u64)))
        (RecordOk)]
      [(RecordRejected error) (RecordRejected error)])))

;: Replace the live bytes of a caller-owned buffer with one complete record.
;: The buffer has to hold the header, inner plaintext and tag. Any failure
;: preserves both the buffer and the write sequence.
(define (protect-into!
  [state : (&mut TlsWriteEpoch)]
  [content-type : i64]
  [content : (& bytes)]
  [padding : i64]
  [output : (&mut buf.ByteBuf)]) : TlsRecordStatus
  (let
    [length : i64 (buf.bytes-length content)]
    (match (protect-preflight state content-type length padding)
      [(RecordRejected error) (return (RecordRejected error))]
      [(RecordOk) unit])
    (let
      [required : i64 (+ (+ length padding) 22)]
      (when
        (< (buf.capacity output) required)
        (return (RecordRejected (OutputTooSmall required))))
      (unsafe
        (protect-preflighted! state content-type content padding output)))))

;: Protect one record into a fresh buffer in the active arena.
(define (protect!
  [state : (&mut TlsWriteEpoch)]
  [content-type : i64]
  [content : (& bytes)]
  [padding : i64]) : TlsProtectResult
  (let
    [length : i64 (buf.bytes-length content)]
    (match (protect-preflight state content-type length padding)
      [(RecordRejected error) (return (ProtectFailed error))]
      [(RecordOk) unit])
    (let
      [out : buf.ByteBuf (buf.with-capacity (+ (+ length padding) 22))]
      (match (unsafe
        (protect-preflighted! state content-type content padding (&mut out)))
        [(RecordOk) (Protected out)]
        [(RecordRejected error) (ProtectFailed error)]))))

;: Check the entire supplied frame before slicing the ciphertext or tag.
(define (check-frame [frame : (& bytes)] [limit : i64]) : i64
  (let
    [actual : i64 (buf.bytes-length frame)]
    (cond
      [(< actual 5) wire.alert-decode-error]
      [(!=
          (cast (buf.bytes-ref frame 0) : i64)
          wire.content-type-application-data)
        wire.alert-unexpected-message]
      [(!= (wire.read-be frame 1 2) 771) wire.alert-decode-error]
      [else
        (let
          [length : i64 (wire.read-be frame 3 2)]
          (cond
            [(or
                (> length (+ (max-inner-length) (tag-length)))
                (> length (+ limit (tag-length))))
              wire.alert-record-overflow]
            [(!= actual (+ 5 length)) wire.alert-decode-error]
            [(<= length (tag-length)) wire.alert-bad-record-mac]
            [else 0]))])))

(unsafe
  (define (open-record!
    [epoch : (& RecordEpoch)]
    [frame : (& bytes)]
    [sequence : u64]
    [output : (&mut buf.ByteBuf)]) : i64
    (let
      [length : i64 (- (- (buf.bytes-length frame) 5) (tag-length))]
      [iv : (Ptr u8)
        (match (unsafe
          (hkdf.okm-read-pointer (& epoch.iv) 0 12))
          [(SecretReadOk pointer) pointer]
          [(SecretReadErr _) (return wire.alert-internal-error)])]
      [nonce : gcm.GcmNonce (gcm.GcmNonce (make-array u8 12))]
      [tag : gcm.GcmTag
        (match (gcm.tag-from-bytes
          (buf.bytes-slice-view frame (+ 5 length) (tag-length)))
          [(GcmTagOk value) value]
          [(GcmTagErr _) (return wire.alert-internal-error)])]
      (unsafe
        (fill-nonce! (&mut nonce) iv sequence))
      (let
        [alert : i64
          (with-arena
            scratch
            (match (gcm.open
              (& epoch.key)
              (& nonce)
              (buf.bytes-slice-view frame 0 5)
              (buf.bytes-slice-view frame 5 length)
              (& tag))
              [(GcmOpenErr (GcmAuthentication)) wire.alert-bad-record-mac]
              [(GcmOpenErr _) wire.alert-internal-error]
              [(GcmOpenOk plaintext)
                ;; The checked frame fits the receiver's reusable buffer.
                (unsafe
                  (string.str-copy-bytes-into
                    (buf.bytes-data (buf.as-bytes (& plaintext)))
                    (__tl_array-data output.slots)
                    0
                    length)
                  (wipe-bytes! (__tl_array-data plaintext.slots) length))
                (set! output.len length)
                0]))]
        (unsafe
          (wipe-bytes! (ptr-cast (ptr-addr-of nonce.octets) : (MutPtr u8)) 12))
        alert))))

;: Framing result before the authenticated epoch is published.
(defenum RecordHandshakeStep
  (OrdinaryContent)
  (CompleteKeyUpdate i64)
  (FramingAlert i64))

;: Track only handshake boundaries. Ordinary bodies remain in their records.
;: The request octet is decoded directly from the record that completes it.
(define (note-handshake!
  [cursor : (&mut RecordHandshakeCursor)]
  [content-type : i64]
  [content : (& bytes)]) : RecordHandshakeStep
  (when
    (!= content-type wire.content-type-handshake)
    (return
      (if (= cursor.header-bytes 0)
        (OrdinaryContent)
        (FramingAlert wire.alert-unexpected-message))))
  (let
    [offset : i64 0]
    [length : i64 (buf.bytes-length content)]
    (while (< offset length)
      (when
        (< cursor.header-bytes wire.handshake-header-length)
        (let
          [octet : i64 (wire.read-be content offset 1)]
          (if (= cursor.header-bytes 0)
            (begin
              (set! cursor.kind octet)
              (set! cursor.remaining 0))
            (set! cursor.remaining (bit-or (shl cursor.remaining 8) octet))))
        (set! offset (+ offset 1))
        (set! cursor.header-bytes (+ cursor.header-bytes 1))
        (when (< cursor.header-bytes wire.handshake-header-length) (continue))
        (when
          (and
            (= cursor.kind wire.handshake-key-update)
            (!= cursor.remaining 1))
          (return (FramingAlert wire.alert-decode-error))))
      (when
        (= cursor.kind wire.handshake-key-update)
        (when (= offset length) (break))
        (when
          (!= (+ offset 1) length)
          (return (FramingAlert wire.alert-unexpected-message)))
        (return
          (match (wire.decode-key-update
            (buf.bytes-slice-view content offset 1))
            [(TlsCodeOk request) (CompleteKeyUpdate request)]
            [(TlsCodeErr error) (FramingAlert error.alert)])))
      (let
        [available : i64 (- length offset)]
        (when
          (> cursor.remaining available)
          (set! cursor.remaining (- cursor.remaining available))
          (break))
        (set! offset (+ offset cursor.remaining))
        (set! cursor.header-bytes 0)))
    (OrdinaryContent)))

;: Accept only a complete protected frame. Authentication consumes the sequence
;: before parsing the inner plaintext. Every alert consumes and retires the epoch.
(define (unprotect-input [input : ReadInput] [frame : (& bytes)]) : TlsUnprotectResult
  (let
    [state input.state]
    (when
      state.exhausted
      (close-read state)
      (return (ReceiveAlert wire.alert-unexpected-message)))
    (let
      [alert : i64 (check-frame frame state.epoch.limit)]
      (when (!= alert 0) (close-read state) (return (ReceiveAlert alert))))
    (let
      [sequence : u64 state.sequence]
      [alert : i64
        (unsafe
          (open-record! (& state.epoch) frame sequence (&mut state.plaintext)))]
      (when (!= alert 0) (close-read state) (return (ReceiveAlert alert)))
      (let
        [length : i64 (buf.len (& state.plaintext))]
        [end : i64 length]
        (if (= sequence (last-sequence))
          (set! state.exhausted true)
          (set! state.sequence (+ sequence (cast 1 : u64))))
        (while (and
          (> end 0)
          (= (buf.ref (& state.plaintext) (- end 1)) (cast 0 : u8)))
          (set! end (- end 1)))
        (let
          [content-type : i64
            (if (= end 0)
              0
              (cast (buf.ref (& state.plaintext) (- end 1)) : i64))]
          (unless
            (and (> end 0) (inner-type-valid? content-type (- end 1)))
            (clear-plaintext! (&mut state.plaintext))
            (close-read state)
            (return (ReceiveAlert wire.alert-unexpected-message)))
          (match (note-handshake!
            (&mut state.handshake)
            content-type
            (buf.bytes-slice-view
              (buf.as-bytes (& state.plaintext))
              0
              (- end 1)))
            [(FramingAlert alert)
              (clear-plaintext! (&mut state.plaintext))
              (close-read state)
              (ReceiveAlert alert)]
            [(CompleteKeyUpdate request)
              (AuthenticatedKeyUpdate
                (TlsPeerKeyUpdate
                  (TlsRecordEvent state content-type (- end 1) sequence)
                  request))]
            [(OrdinaryContent)
              (Authenticated
                (TlsRecordEvent state content-type (- end 1) sequence))]))))))

;: Consume the receiver to authenticate a complete frame or return a fatal alert.
(defmacro (unprotect [state : Expr] [frame : Expr]) : TlsUnprotectResult
  `(unprotect-input (ReadInput ,state) ,frame))

;: Continue reading under the same key after processing an event.
(define (continue-read-input [input : EventInput]) : TlsReadEpoch
  (clear-plaintext! (&mut input.event.receiver.plaintext))
  input.event.receiver)

;: Consume the event and recover its receiving epoch for the next record.
(defmacro (continue-read [event : Expr]) : TlsReadEpoch
  `(continue-read-input (EventInput ,event)))

;: A KeyUpdate encodes one request octet after the wire handshake header.
;: The handshake driver owns message ordering and response policy.
(define (key-update-code [encoded : (& bytes)]) : wire.TlsCodeResult
  (if (and
    (>= (buf.bytes-length encoded) wire.handshake-header-length)
    (= (wire.read-be encoded 0 1) wire.handshake-key-update)
    (=
      (wire.read-be encoded 1 3)
      (- (buf.bytes-length encoded) wire.handshake-header-length)))
    (wire.decode-key-update (wire.handshake-body encoded))
    (wire.TlsCodeErr
      (wire.TlsWireError
        wire.error-illegal-value
        0
        wire.alert-illegal-parameter))))

;: Protect the already encoded KeyUpdate under the old key. The only route
;: back to a writer after success is acknowledgement followed by commit.
;: A response at the local generation ceiling is ignored.
(define (begin-key-update-input
  [input : WriteInput]
  [encoded : (& bytes)]
  [padding : i64]
  [response : bool]) : TlsBeginUpdateResult
  (let
    [state input.state]
    [request : i64
      (match (key-update-code encoded)
        [(TlsCodeOk value) value]
        [(TlsCodeErr _) (return (UpdateRejected (InvalidKeyUpdate) state))])]
    (when
      (and response (!= request wire.key-update-not-requested))
      (return (UpdateRejected (InvalidKeyUpdate) state)))
    (when
      (= state.epoch.generation (send-generation-limit))
      (if response
        (return (UpdateIgnored state))
        (begin
          (close-write state)
          (return (UpdateClosed (WriteGenerationExhausted))))))
    (match (protect-preflight (& state) wire.content-type-handshake 5 padding)
      [(RecordRejected error) (return (UpdateRejected error state))]
      [_ unit])
    (match (unsafe
      (stage-epoch (& state.epoch) (+ state.epoch.generation (cast 1 : u64))))
      [(EpochFailed error) (UpdateRejected error state)]
      [(EpochReady next)
        (match (protect!
          (&mut state)
          wire.content-type-handshake
          encoded
          padding)
          [(ProtectFailed error)
            (close-record-epoch next)
            (UpdateRejected error state)]
          [(Protected record)
            (UpdatePending
              (TlsPendingUpdate
                state
                (TlsWriteEpoch next (cast 0 : u64))
                record
                0))])])))

;: Move the writer into an old-key ciphertext and staged next generation.
(defmacro (begin-key-update
  [state : Expr]
  [encoded : Expr]
  [padding : Expr]
  [response : Expr]) : TlsBeginUpdateResult
  `(begin-key-update-input (WriteInput ,state) ,encoded ,padding ,response))

;: Borrow the exact remaining transport bytes until the next acknowledgement.
(define (pending-bytes [pending : (& TlsPendingUpdate)]) : (& bytes)
  (buf.bytes-slice-view
    (buf.as-bytes (& pending.record))
    pending.acknowledged
    (- (buf.len (& pending.record)) pending.acknowledged)))

;: Advance only by a count within the remaining ciphertext.
(define (acknowledge! [pending : (&mut TlsPendingUpdate)] [count : i64]) : TlsRecordStatus
  (if (or
    (< count 0)
    (> count (- (buf.len (& pending.record)) pending.acknowledged)))
    (RecordRejected (InvalidAcknowledgement))
    (begin
      (set! pending.acknowledged (+ pending.acknowledged count))
      (RecordOk))))

;: Install the staged writer after the entire old-key record was acknowledged.
(define (commit-key-update-input [input : PendingInput]) : TlsCommitUpdateResult
  (if (!= input.pending.acknowledged (buf.len (& input.pending.record)))
    (UpdateIncomplete input.pending)
    (match input.pending
      [(TlsPendingUpdate old next _ _)
        (close-write old)
        (UpdateCommitted next)])))

;: Consume a pending update to commit it after the final acknowledgement.
(defmacro (commit-key-update [pending : Expr]) : TlsCommitUpdateResult
  `(commit-key-update-input (PendingInput ,pending)))

;: The checked request octet for the handshake driver's response policy.
(define (update-request [update : (& TlsPeerKeyUpdate)]) : i64
  update.request)

;: The generation that authenticated the record completing the KeyUpdate.
(define (update-generation [update : (& TlsPeerKeyUpdate)]) : u64
  (event-generation (& update.event)))

;: The old-key sequence of the record completing the KeyUpdate.
(define (update-sequence [update : (& TlsPeerKeyUpdate)]) : u64
  (event-sequence (& update.event)))

;: Borrow the entire final record content, including any preceding messages.
(define (update-content [update : (& TlsPeerKeyUpdate)]) : (& bytes)
  (event-content (& update.event)))

;: Consume the checked, boundary-aligned update and retire the old key.
(define (accept-key-update-input [input : PeerUpdateInput]) : TlsAcceptUpdateResult
  (clear-plaintext! (&mut input.update.event.receiver.plaintext))
  ;; The unsigned generation is informational and may wrap. The event
  ;; always owns the exact receiving epoch, independent of this count.
  (match (unsafe
    (stage-epoch
      (& input.update.event.receiver.epoch)
      (+ input.update.event.receiver.epoch.generation (cast 1 : u64))))
    [(EpochFailed error)
      (close-event input.update.event)
      (PeerUpdateAlert
        (match error
          [(UpdateUnavailable) wire.alert-unexpected-message]
          [_ wire.alert-internal-error]))]
    [(EpochReady next)
      (match input.update.event
        [(TlsRecordEvent receiver _ _ _)
          (match receiver
            [(TlsReadEpoch old plaintext _ _ _)
              (close-record-epoch old)
              (PeerUpdated
                (TlsReadEpoch
                  next
                  plaintext
                  (cast 0 : u64)
                  false
                  (RecordHandshakeCursor 0 0 0)))])])]))

;: Consume the authenticated event and verify its decoded peer KeyUpdate.
(defmacro (accept-key-update [event : Expr]) : TlsAcceptUpdateResult
  `(accept-key-update-input (PeerUpdateInput ,event)))

(cfg test (import stdlib.io))
(cfg test (import stdlib.profile))
(cfg test (import stdlib.test))

(cfg
  test
  (define (test-writer [limit : i64]) : TlsWriteEpoch
    (match (write-application (schedule.record-test-traffic) limit)
      [(WriteReady state) state]
      [_ (io.panic "record test writer setup")])))

(cfg
  test
  (define (test-reader [limit : i64]) : TlsReadEpoch
    (match (read-application (schedule.record-test-traffic) limit)
      [(ReadReady state) state]
      [_ (io.panic "record test reader setup")])))

(cfg
  test
  (define (test-event [result : TlsUnprotectResult]) : TlsRecordEvent
    (match result
      [(Authenticated event) event]
      [_ (io.panic "expected authenticated record")])))

(cfg
  test
  (define (test-update [result : TlsUnprotectResult]) : TlsPeerKeyUpdate
    (match result
      [(AuthenticatedKeyUpdate update) update]
      [_ (io.panic "expected authenticated KeyUpdate")])))

(cfg
  test
  (define (test-record [result : TlsProtectResult]) : buf.ByteBuf
    (match result
      [(Protected ciphertext) ciphertext]
      [_ (io.panic "expected protected record")])))

(cfg
  test
  (define (expect-bytes [actual : (& bytes)] [hex : (& str)]) : unit
    (let
      [expected : buf.ByteBuf (schedule.hex-bytes hex)]
      [view : (& expected bytes) (buf.as-bytes (& expected))]
      (test.assert-i64-eq
        (buf.bytes-length actual)
        (buf.bytes-length view)
        "record fixture length")
      (let
        [index : i64 0]
        (while (< index (buf.bytes-length view))
          (test.assert-true
            (= (buf.bytes-ref actual index) (buf.bytes-ref view index))
            "record fixture bytes")
          (set! index (+ index 1)))))))

(cfg
  test
  (unsafe
    (define (retirement-probe [epoch : (& RecordEpoch)]) : (Tuple
        (Ptr u8)
        (Ptr u8)
        (Ptr u8)
        (Ptr u8))
      (tuple
        (schedule.read-pointer
          (unsafe
            (secret.bytes-read-pointer (& epoch.key.schedule.expanded) 0 176)))
        (schedule.read-pointer
          (unsafe
            (secret.fixed-read-pointer (& epoch.key.h) 0 16)))
        (schedule.read-pointer
          (unsafe
            (hkdf.okm-read-pointer (& epoch.iv) 0 12)))
        (match (& epoch.traffic)
          [(ApplicationTraffic traffic)
            (unsafe
              (schedule.record-test-traffic-pointer traffic))]
          [_ (io.panic "expected application traffic in cleanup probe")])))))

(cfg
  test
  (unsafe
    (define (check-retirement
      [addresses : (Tuple (Ptr u8) (Ptr u8) (Ptr u8) (Ptr u8))]) : unit
      (unsafe
        (schedule.assert-wiped
          (tuple-ref addresses 0)
          176
          "retired AES schedule")
        (schedule.assert-wiped (tuple-ref addresses 1) 16 "retired GHASH key")
        (schedule.assert-wiped (tuple-ref addresses 2) 12 "retired static IV")
        (schedule.assert-wiped
          (tuple-ref addresses 3)
          32
          "retired traffic secret")))))

; Independent fixture bytes: TLS HKDF labels over the test application secret
; and AESGCM from Python cryptography (OpenSSL backend). Key and static IV:
; fa198d80eb1b3fd0b41e1864158e929f / c6682950669b076d95daea56.
(test
  tls-record-padding-and-preflight
  (with
    ([writer (test-writer 13) close-write])
    (let
      [input : buf.ByteBuf (schedule.hex-bytes "007265636f726400")]
      [content : (& input bytes) (buf.as-bytes (& input))]
      (match (protect!
        (&mut writer)
        wire.content-type-application-data
        content
        9223372036854775807)
        [(ProtectFailed (InvalidInnerLength)) unit]
        [_ (io.panic "huge padding accepted")])
      (match (protect!
        (&mut writer)
        wire.content-type-application-data
        content
        -1)
        [(ProtectFailed (InvalidInnerLength)) unit]
        [_ (io.panic "negative padding accepted")])
      (match (protect!
        (&mut writer)
        wire.content-type-change-cipher-spec
        content
        0)
        [(ProtectFailed (InvalidInnerType)) unit]
        [_ (io.panic "protected CCS accepted")])
      (match (protect!
        (&mut writer)
        wire.content-type-handshake
        (buf.str-as-bytes "")
        0)
        [(ProtectFailed (InvalidInnerType)) unit]
        [_ (io.panic "empty handshake accepted")])
      (match (protect!
        (&mut writer)
        wire.content-type-alert
        (buf.str-as-bytes "")
        0)
        [(ProtectFailed (InvalidInnerType)) unit]
        [_ (io.panic "empty alert accepted")])
      (match (protect!
        (&mut writer)
        wire.content-type-application-data
        content
        5)
        [(ProtectFailed (InvalidInnerLength)) unit]
        [_ (io.panic "reduced inner limit excluded padding")])
      (let
        [small : buf.ByteBuf (schedule.hex-bytes "123456")]
        (match (protect-into!
          (&mut writer)
          wire.content-type-application-data
          content
          4
          (&mut small))
          [(RecordRejected (OutputTooSmall 34)) unit]
          [_ (io.panic "undersized output accepted")])
        (expect-bytes (buf.as-bytes (& small)) "123456"))
      (test.assert-true
        (= writer.sequence (cast 0 : u64))
        "preflight preserved sequence")
      (let
        [ciphertext : buf.ByteBuf
          (test-record
            (protect!
              (&mut writer)
              wire.content-type-application-data
              content
              4))]
        (expect-bytes
          (buf.as-bytes (& ciphertext))
          "170303001de99141026aa738bfba5ff39cccb6dbda190d7a0edda62f677a25137730")
        (with
          ([event
              (test-event
                (unprotect (test-reader 13) (buf.as-bytes (& ciphertext))))
              close-event])
          (test.assert-true
            (= (event-sequence (& event)) (cast 0 : u64))
            "first read sequence")
          (expect-bytes (event-content (& event)) "007265636f726400"))))))

(cfg
  test
  (unsafe
    (define (plaintext-pointer [reader : (& TlsReadEpoch)]) : (Ptr u8)
      (unsafe
        (ptr-cast (__tl_array-data reader.plaintext.slots) : (Ptr u8))))))

(cfg
  test
  (define (expect-receive-alert
    [input : ReadInput]
    [frame : (& bytes)]
    [expected : i64]) : unit
    (let
      [state input.state]
      [plaintext : (Ptr u8)
        (unsafe
          (plaintext-pointer (& state)))]
      [capacity : i64 state.epoch.limit]
      [addresses : (Tuple (Ptr u8) (Ptr u8) (Ptr u8) (Ptr u8))
        (unsafe
          (retirement-probe (& state.epoch)))]
      (match (unprotect state frame)
        [(ReceiveAlert alert)
          (test.assert-i64-eq alert expected "fatal receive alert")]
        [(Authenticated event)
          (close-event event)
          (io.panic "malformed record exposed plaintext")]
        [(AuthenticatedKeyUpdate update)
          (close-peer-key-update update)
          (io.panic "malformed record authorized a KeyUpdate")])
      (unsafe
        (check-retirement addresses)
        (schedule.assert-wiped
          plaintext
          capacity
          "failed receive plaintext scratch")))))

(test
  tls-record-receive-failures
  (let
    [all-zero : buf.ByteBuf
      (schedule.hex-bytes "1703030013e9e32457093d3231cd6ce568ee93db73422b9b")]
    [empty-handshake : buf.ByteBuf
      (schedule.hex-bytes "1703030011ff978063ccc8cb3fdd20d88e0abd08698f")]
    [empty-alert : buf.ByteBuf
      (schedule.hex-bytes "1703030011fcc1337f9fa5d7c7b3f1bcbfe2efd4afdb")]
    [protected-ccs : buf.ByteBuf
      (schedule.hex-bytes "1703030013e8f7246d689d90c3e5af1dea03cdcba12bfc83")]
    [unknown-type : buf.ByteBuf
      (schedule.hex-bytes "1703030013e81c24bd2440bfe676a5bbab16c7119a753b87")]
    [valid : buf.ByteBuf
      (schedule.hex-bytes
        "170303001de99141026aa738bfba5ff39cccb6dbda190d7a0edda62f677a25137730")]
    [inside : (& valid bytes) (buf.as-bytes (& valid))]
    [length : i64 (buf.len (& valid))]
    (expect-receive-alert
      (ReadInput (test-reader 13))
      (buf.as-bytes (& all-zero))
      wire.alert-unexpected-message)
    (expect-receive-alert
      (ReadInput (test-reader 13))
      (buf.as-bytes (& empty-handshake))
      wire.alert-unexpected-message)
    (expect-receive-alert
      (ReadInput (test-reader 13))
      (buf.as-bytes (& empty-alert))
      wire.alert-unexpected-message)
    (expect-receive-alert
      (ReadInput (test-reader 13))
      (buf.as-bytes (& protected-ccs))
      wire.alert-unexpected-message)
    (expect-receive-alert
      (ReadInput (test-reader 13))
      (buf.as-bytes (& unknown-type))
      wire.alert-unexpected-message)
    (expect-receive-alert
      (ReadInput (test-reader 12))
      inside
      wire.alert-record-overflow)
    (expect-receive-alert
      (ReadInput (test-reader 13))
      (buf.bytes-slice-view inside 0 4)
      wire.alert-decode-error)
    (expect-receive-alert
      (ReadInput (test-reader 13))
      (buf.bytes-slice-view inside 0 (- length 1))
      wire.alert-decode-error)
    (let
      [wrong-sequence : TlsReadEpoch (test-reader 13)]
      (set! wrong-sequence.sequence (cast 1 : u64))
      (expect-receive-alert
        (ReadInput wrong-sequence)
        inside
        wire.alert-bad-record-mac))
    ;; Outer type, version, ciphertext, padding ciphertext, and tag.
    (let
      [positions : (Array i64 5) (array 0 2 5 17 (- length 1))]
      [alerts : (Array i64 5)
        (array
          wire.alert-unexpected-message
          wire.alert-decode-error
          wire.alert-bad-record-mac
          wire.alert-bad-record-mac
          wire.alert-bad-record-mac)]
      [index : i64 0]
      (while (< index 5)
        (let
          [mutated : buf.ByteBuf (buf.from-bytes inside)]
          [at : i64 (array-ref positions index)]
          (set!
            mutated
            (buf.set!
              mutated
              at
              (bit-xor (buf.bytes-ref inside at) (cast 1 : u8))))
          (expect-receive-alert
            (ReadInput (test-reader 13))
            (buf.as-bytes (& mutated))
            (array-ref alerts index)))
        (set! index (+ index 1))))
    (let
      [modified-aad : buf.ByteBuf (buf.push (buf.from-bytes inside) 0)]
      (set! modified-aad (buf.set! modified-aad 4 30))
      (expect-receive-alert
        (ReadInput (test-reader 14))
        (buf.as-bytes (& modified-aad))
        wire.alert-bad-record-mac))
    (let
      [overflow : (Array u8 5) (array 23 3 3 64 18)]
      [no-inner : buf.ByteBuf
        (schedule.hex-bytes "170303001000000000000000000000000000000000")]
      (expect-receive-alert
        (ReadInput (test-reader (max-inner-length)))
        (__tl_bytes-view overflow 0 5)
        wire.alert-record-overflow)
      (expect-receive-alert
        (ReadInput (test-reader (max-inner-length)))
        (buf.as-bytes (& no-inner))
        wire.alert-bad-record-mac))))

(test
  tls-record-suite-maxima
  (with
    ([writer (test-writer (max-inner-length)) close-write])
    (let
      [content : buf.ByteBuf (buf.with-capacity (- (max-inner-length) 1))]
      (set! content.len (- (max-inner-length) 1))
      (let
        [ciphertext : buf.ByteBuf
          (test-record
            (protect!
              (&mut writer)
              wire.content-type-application-data
              (buf.as-bytes (& content))
              0))]
        (test.assert-i64-eq
          (buf.len (& ciphertext))
          16406
          "exact AES-GCM record maximum")
        (with
          ([event
              (test-event
                (unprotect
                  (test-reader (max-inner-length))
                  (buf.as-bytes (& ciphertext))))
              close-event])
          (test.assert-i64-eq
            (buf.bytes-length (event-content (& event)))
            16384
            "maximum content preserved")))
      (match (protect!
        (&mut writer)
        wire.content-type-application-data
        (buf.as-bytes (& content))
        1)
        [(ProtectFailed (InvalidInnerLength)) unit]
        [_ (io.panic "one byte over suite limit accepted")]))))

(test
  tls-record-sequence-boundaries
  (let
    [high : buf.ByteBuf
      (schedule.hex-bytes "1703030014e08c5d35414273eee8e90dbe5d4d336f82d11914")]
    [penultimate : buf.ByteBuf
      (schedule.hex-bytes "1703030014471db4692848a9a890713e140c8cc5ddc74162d8")]
    [last : buf.ByteBuf
      (schedule.hex-bytes "17030300148e519d0a1c10012982fd495ee3851b33daa9619a")]
    (with
      ([writer (test-writer 4) close-write])
      (set! writer.sequence (- (send-record-limit) (cast 1 : u64)))
      (let
        [ciphertext : buf.ByteBuf
          (test-record
            (protect!
              (&mut writer)
              wire.content-type-application-data
              (buf.str-as-bytes "")
              0))]
        (expect-bytes
          (buf.as-bytes (& ciphertext))
          "1703030011800c81e8b410d4d7d9381735d7cd0c768f")
        (test.assert-true
          (= (write-records-remaining (& writer)) (cast 0 : u64))
          "exact sender limit"))
      (match (protect!
        (&mut writer)
        wire.content-type-application-data
        (buf.str-as-bytes "")
        0)
        [(ProtectFailed (UpdateRequired)) unit]
        [_ (io.panic "sender exceeded key use limit")]))
    (let
      [reader : TlsReadEpoch (test-reader 4)]
      (set! reader.sequence (send-record-limit))
      (with
        ([event
            (test-event (unprotect reader (buf.as-bytes (& high))))
            close-event])
        (test.assert-true
          (= (event-sequence (& event)) (send-record-limit))
          "sender-only threshold")))
    (let
      [reader : TlsReadEpoch (test-reader 4)]
      (set! reader.sequence (- (last-sequence) (cast 1 : u64)))
      (let
        [before : TlsRecordEvent
          (test-event (unprotect reader (buf.as-bytes (& penultimate))))]
        (test.assert-true
          (= (event-sequence (& before)) (- (last-sequence) (cast 1 : u64)))
          "penultimate nonce")
        (let
          [event : TlsRecordEvent
            (test-event
              (unprotect (continue-read before) (buf.as-bytes (& last))))]
          (test.assert-true
            (= (event-sequence (& event)) (last-sequence))
            "final nonce")
          (expect-receive-alert
            (ReadInput (continue-read event))
            (buf.as-bytes (& last))
            wire.alert-unexpected-message))))))

(cfg
  test
  (define (test-pending [result : TlsBeginUpdateResult]) : TlsPendingUpdate
    (match result
      [(UpdatePending pending) pending]
      [_ (io.panic "expected pending update")])))

(test
  tls-record-key-update
  (let
    [encoded : buf.ByteBuf
      (wire.encode-key-update (buf.with-capacity 5) wire.key-update-requested)]
    [view : (& encoded bytes) (buf.as-bytes (& encoded))]
    [send : TlsWriteEpoch (test-writer 8)]
    [read : TlsReadEpoch (test-reader 8)]
    [read-buffer : (Ptr u8)
      (unsafe
        (plaintext-pointer (& read)))]
    [old-send : (Tuple (Ptr u8) (Ptr u8) (Ptr u8) (Ptr u8))
      (unsafe
        (retirement-probe (& send.epoch)))]
    [old-read : (Tuple (Ptr u8) (Ptr u8) (Ptr u8) (Ptr u8))
      (unsafe
        (retirement-probe (& read.epoch)))]
    [pending : TlsPendingUpdate
      (test-pending (begin-key-update send view 0 false))]
    (expect-bytes
      (pending-bytes (& pending))
      "1703030016f1e3246004c3d00a0512ec02ad792fe715f6539b0bb4")
    (let
      [event : TlsPeerKeyUpdate
        (test-update (unprotect read (pending-bytes (& pending))))]
      (expect-bytes (update-content (& event)) "1800000101")
      (test.assert-true
        (= (update-generation (& event)) (cast 0 : u64))
        "authenticated under old epoch")
      (match (acknowledge! (&mut pending) 28)
        [(RecordRejected (InvalidAcknowledgement)) unit]
        [_ (io.panic "oversized acknowledgement accepted")])
      (expect-bytes
        (pending-bytes (& pending))
        "1703030016f1e3246004c3d00a0512ec02ad792fe715f6539b0bb4")
      (match (acknowledge! (&mut pending) 27)
        [(RecordOk) unit]
        [_ (io.panic "exact acknowledgement refused")])
      (match (commit-key-update pending)
        [(UpdateCommitted next)
          (unsafe
            (check-retirement old-send))
          (match (accept-key-update event)
            [(PeerUpdated receiver)
              (unsafe
                (check-retirement old-read))
              (test.assert-true
                (unsafe
                  (= read-buffer (plaintext-pointer (& receiver))))
                "read buffer reused across update")
              (let
                [plain : (Array u8 1) (array 0)]
                [ciphertext : buf.ByteBuf
                  (test-record
                    (protect!
                      (&mut next)
                      wire.content-type-application-data
                      (__tl_bytes-view plain 0 1)
                      0))]
                (expect-bytes
                  (buf.as-bytes (& ciphertext))
                  "170303001277cb1cd9e775837bffcb5db5f9238fd613d7")
                (close-write next)
                (with
                  ([updated
                      (test-event
                        (unprotect receiver (buf.as-bytes (& ciphertext))))
                      close-event])
                  (test.assert-true
                    (= (event-generation (& updated)) (cast 1 : u64))
                    "new generation")
                  (test.assert-true
                    (= (event-sequence (& updated)) (cast 0 : u64))
                    "new sequence zero")
                  (expect-bytes (event-content (& updated)) "00")))]
            [_ (io.panic "peer update rejected")])]
        [_ (io.panic "complete KeyUpdate did not commit")]))))

(test
  tls-record-key-update-retirement-and-caps
  (let
    [encoded : buf.ByteBuf
      (wire.encode-key-update
        (buf.with-capacity 5)
        wire.key-update-not-requested)]
    [view : (& encoded bytes) (buf.as-bytes (& encoded))]
    [writer : TlsWriteEpoch (test-writer 8)]
    (set! writer.epoch.generation (- (send-generation-limit) (cast 1 : u64)))
    (let
      [pending : TlsPendingUpdate
        (test-pending (begin-key-update writer view 0 false))]
      [old : (Tuple (Ptr u8) (Ptr u8) (Ptr u8) (Ptr u8))
        (unsafe
          (retirement-probe (& pending.old.epoch)))]
      [staged : (Tuple (Ptr u8) (Ptr u8) (Ptr u8) (Ptr u8))
        (unsafe
          (retirement-probe (& pending.next.epoch)))]
      (test.assert-true
        (= (write-generation (& pending.next)) (send-generation-limit))
        "final local generation allowed")
      (cancel-key-update pending)
      (unsafe
        (check-retirement old)
        (check-retirement staged)))
    (let
      [capped : TlsWriteEpoch (test-writer 8)]
      (set! capped.epoch.generation (send-generation-limit))
      (match (begin-key-update capped view 0 true)
        [(UpdateIgnored same)
          (let
            [addresses : (Tuple (Ptr u8) (Ptr u8) (Ptr u8) (Ptr u8))
              (unsafe
                (retirement-probe (& same.epoch)))]
            (test.assert-true
              (= same.sequence (cast 0 : u64))
              "ignored response kept sequence")
            (match (begin-key-update same view 0 false)
              [(UpdateClosed (WriteGenerationExhausted))
                (unsafe
                  (check-retirement addresses))]
              [_ (io.panic "send epoch overflow did not close")]))]
        [_ (io.panic "response at cap wasn't ignored")]))))

(test
  tls-record-fragmented-peer-update
  (with
    ([writer (test-writer 8) close-write])
    (let
      [message : buf.ByteBuf
        (wire.encode-key-update (buf.with-capacity 5) wire.key-update-requested)]
      [view : (& message bytes) (buf.as-bytes (& message))]
      [first : buf.ByteBuf
        (test-record
          (protect!
            (&mut writer)
            wire.content-type-handshake
            (buf.bytes-slice-view view 0 3)
            2))]
      [last : buf.ByteBuf
        (test-record
          (protect!
            (&mut writer)
            wire.content-type-handshake
            (buf.bytes-slice-view view 3 2)
            1))]
      [reader : TlsReadEpoch (test-reader 8)]
      (set! reader.epoch.generation (send-generation-limit))
      (let
        [part : TlsRecordEvent
          (test-event (unprotect reader (buf.as-bytes (& first))))]
        [event : TlsPeerKeyUpdate
          (test-update (unprotect (continue-read part) (buf.as-bytes (& last))))]
        (match (accept-key-update event)
          [(PeerUpdated next)
            (test.assert-true
              (=
                next.epoch.generation
                (+ (send-generation-limit) (cast 1 : u64)))
              "peer exceeded sender-only cap")
            (close-read next)]
          [_ (io.panic "fragmented peer KeyUpdate refused")])))))

(cfg
  test
  (define (test-handshake-record
    [writer : (&mut TlsWriteEpoch)]
    [hex : (& str)]) : buf.ByteBuf
    (let
      [content : buf.ByteBuf (schedule.hex-bytes hex)]
      (test-record
        (protect!
          writer
          wire.content-type-handshake
          (buf.as-bytes (& content))
          0)))))

(cfg
  test
  (define (reject-handshake [hex : (& str)] [alert : i64]) : unit
    (with
      ([writer (test-writer 16) close-write])
      (let
        [bad : buf.ByteBuf (test-handshake-record (&mut writer) hex)]
        (expect-receive-alert
          (ReadInput (test-reader 16))
          (buf.as-bytes (& bad))
          alert)))))

(test
  tls-record-key-update-framing-alerts
  (reject-handshake "180000010104" wire.alert-unexpected-message)
  (reject-handshake "1800000102" wire.alert-illegal-parameter)
  (reject-handshake "18000000" wire.alert-decode-error)
  (reject-handshake "18000002" wire.alert-decode-error))

(test
  tls-record-final-nonce-key-update
  (let
    [frame : buf.ByteBuf
      (schedule.hex-bytes
        "17030300165a469d0bfcbafcebdd17a3ddf3ef61bbb2bae2d0f943")]
    [reader : TlsReadEpoch (test-reader 6)]
    (set! reader.sequence (last-sequence))
    (let
      [update : TlsPeerKeyUpdate
        (test-update (unprotect reader (buf.as-bytes (& frame))))]
      (test.assert-true
        (= (update-sequence (& update)) (last-sequence))
        "final old-key nonce")
      (match (accept-key-update update)
        [(PeerUpdated next)
          (test.assert-true
            (= next.sequence (cast 0 : u64))
            "new sequence zero")
          (test.assert-true (not next.exhausted) "new key available")
          (close-read next)]
        [_ (io.panic "KeyUpdate on final nonce refused")]))))

(test
  tls-record-close-peer-update
  (with
    ([writer (test-writer 16) close-write])
    (let
      [reader : TlsReadEpoch (test-reader 16)]
      [addresses : (Tuple (Ptr u8) (Ptr u8) (Ptr u8) (Ptr u8))
        (unsafe
          (retirement-probe (& reader.epoch)))]
      [frame : buf.ByteBuf (test-handshake-record (&mut writer) "1800000100")]
      [update : TlsPeerKeyUpdate
        (test-update (unprotect reader (buf.as-bytes (& frame))))]
      (close-peer-key-update update)
      (unsafe
        (check-retirement addresses)))))

(test
  tls-record-interleaved-key-update
  (with
    ([writer (test-writer 16) close-write])
    (let
      [header : buf.ByteBuf (test-handshake-record (&mut writer) "18000001")]
      [data : buf.ByteBuf
        (test-record
          (protect!
            (&mut writer)
            wire.content-type-application-data
            (buf.str-as-bytes "x")
            0))]
      [part : TlsRecordEvent
        (test-event (unprotect (test-reader 16) (buf.as-bytes (& header))))]
      (expect-receive-alert
        (ReadInput (continue-read part))
        (buf.as-bytes (& data))
        wire.alert-unexpected-message))))

(test
  tls-record-same-final-fragment-different-readers
  (with
    ([left (test-writer 16) close-write] [right (test-writer 16) close-write])
    (let
      ;; Both readers authenticate the same final ciphertext at sequence one.
      ;; The preceding record determines where the ticket body ends.
      [short : buf.ByteBuf (test-handshake-record (&mut left) "04000001")]
      [long : buf.ByteBuf (test-handshake-record (&mut right) "04000006")]
      [last : buf.ByteBuf (test-handshake-record (&mut left) "001800000100")]
      [wire-bytes : (& last bytes) (buf.as-bytes (& last))]
      [a : TlsRecordEvent
        (test-event (unprotect (test-reader 16) (buf.as-bytes (& short))))]
      [b : TlsRecordEvent
        (test-event (unprotect (test-reader 16) (buf.as-bytes (& long))))]
      [framed : TlsPeerKeyUpdate
        (test-update (unprotect (continue-read a) wire-bytes))]
      [embedded : TlsRecordEvent
        (test-event (unprotect (continue-read b) wire-bytes))]
      (match (accept-key-update framed)
        [(PeerUpdated next) (close-read next)]
        [_ (io.panic "coalesced ticket and KeyUpdate refused")])
      (expect-bytes (event-content (& embedded)) "001800000100")
      (close-read (continue-read embedded)))))

(cfg
  test
  (define (stream-certificate
    [writer : (&mut TlsWriteEpoch)]
    [input : ReadInput]
    [message : (& message bytes)]
    [offset : i64]) : TlsReadEpoch
    (let
      [left : i64 (- (buf.bytes-length message) offset)]
      (when (= left 0) (return input.state))
      (let
        [size : i64
          (if (> left wire.max-plaintext-fragment)
            wire.max-plaintext-fragment
            left)]
        [chunk : (& message bytes) (buf.bytes-slice-view message offset size)]
        [ciphertext : buf.ByteBuf
          (test-record (protect! writer wire.content-type-handshake chunk 0))]
        [event : TlsRecordEvent
          (test-event (unprotect input.state (buf.as-bytes (& ciphertext))))]
        (test.assert-i64-eq
          (buf.bytes-length (event-content (& event)))
          size
          "certificate fragment")
        (stream-certificate
          writer
          (ReadInput (continue-read event))
          message
          (+ offset size))))))

(test
  tls-record-large-certificate-framing
  (let
    ;; Repeat the real RFC 8448 CertificateEntry to make a wire-valid list
    ;; larger than the wire reader's default policy. The driver owns PKI.
    [hex : String (schedule.rfc8448-server-certificate)]
    [frame : buf.ByteBuf (schedule.hex-bytes (& hex))]
    [entry : (& frame bytes)
      (buf.bytes-slice-view
        (buf.as-bytes (& frame))
        8
        (- (buf.len (& frame)) 8))]
    [entries : i64 601]
    [list-size : i64 (* entries (buf.bytes-length entry))]
    [message : buf.ByteBuf (buf.with-capacity (+ 8 list-size))]
    [limits : wire.TlsWireLimits (wire.default-limits)]
    [index : i64 0]
    (test.assert-true
      (> list-size limits.max-handshake-body)
      "exceeds default handshake limit")
    (set! message (wire.push-be message wire.handshake-certificate 1))
    (set! message (wire.push-be message (+ 4 list-size) 3))
    (set! message (wire.push-be message 0 1))
    (set! message (wire.push-be message list-size 3))
    (while (< index entries)
      (set! message (buf.append-bytes message entry))
      (set! index (+ index 1)))
    (set! limits.max-certificates entries)
    (set! limits.max-handshake-body wire.max-handshake-body)
    (match (wire.decode-certificate
      (wire.handshake-body (buf.as-bytes (& message)))
      (& limits))
      [(TlsCertificateOk parsed)
        (test.assert-i64-eq
          (array-length parsed.entries)
          entries
          "certificate entries")]
      [_ (io.panic "invalid large certificate fixture")])
    (let
      [cursor : RecordHandshakeCursor (RecordHandshakeCursor 0 0 0)]
      [before : i64 (profile.alloc-total)]
      [offset : i64 0]
      (while (< offset (buf.len (& message)))
        (let
          [left : i64 (- (buf.len (& message)) offset)]
          [count : i64
            (if (> left 113)
              113
              left)]
          (match (note-handshake!
            (&mut cursor)
            wire.content-type-handshake
            (buf.bytes-slice-view (buf.as-bytes (& message)) offset count))
            [(OrdinaryContent) unit]
            [_ (io.panic "certificate classified as KeyUpdate")])
          (set! offset (+ offset count))))
      (test.assert-i64-eq
        (- (profile.alloc-total) before)
        0
        "framing heap allocation")
      (test.assert-i64-eq
        (comptime (size-of (type RecordHandshakeCursor)))
        24
        "fixed framing state"))
    (with
      ([writer (test-writer (max-inner-length)) close-write])
      (let
        [reader : TlsReadEpoch
          (stream-certificate
            (&mut writer)
            (ReadInput (test-reader (max-inner-length)))
            (buf.as-bytes (& message))
            0)]
        [last : buf.ByteBuf (test-handshake-record (&mut writer) "1800000100")]
        [update : TlsPeerKeyUpdate
          (test-update (unprotect reader (buf.as-bytes (& last))))]
        (match (accept-key-update update)
          [(PeerUpdated next) (close-read next)]
          [_ (io.panic "lost boundary after large Certificate")])))))