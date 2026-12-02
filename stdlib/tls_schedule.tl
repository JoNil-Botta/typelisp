;# SHA-256 TLS 1.3 no-PSK key schedule for the full-handshake client.
;#
;# RFC 9846 sections 4.5.3 and 7. Transition results own their secret
;# payloads. Scope successful owners with their close functions or move them
;# to the next transition. Recoverable transition errors return the input
;# owner, which can be retried or closed by the caller.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_hkdf_sha256 as hkdf)
(import stdlib.crypto_hmac_sha256 as hmac)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_sha256 as sha)
(import stdlib.iterator)
(import stdlib.net.tls_transcript as transcript)

;: Public failure details include lengths and primitive errors.
(defenum TlsScheduleError
  (BadLabelLength i64)
  (BadContextLength i64)
  (BadOutputLength i64)
  (BadSharedLength i64)
  (BadFinishedLength i64)
  (HandshakeRecordKeysTaken)
  (ScheduleHkdfError hkdf.HkdfSha256Error)
  (ScheduleHmacError hmac.HmacSha256Error)
  (ScheduleSecretError secret.SecretError)
  (ScheduleTranscriptError transcript.TlsTranscriptError)
  (ScheduleHashError sha.Sha256Error))

;: Owns both handshake traffic secrets and the master secret.
(defstruct TlsHandshake
  (:cleanup close-handshake)
  (client hkdf.HkdfSha256Okm (:owned) (:opaque))
  (server hkdf.HkdfSha256Okm (:owned) (:opaque))
  (master hkdf.HkdfSha256Prk (:owned) (:opaque))
  (client-keys-taken bool (:opaque))
  (server-keys-taken bool (:opaque)))

;: Owns the client handshake traffic secret until client Finished.
(defstruct TlsClientHandshake
  (:cleanup close-client-handshake)
  (traffic hkdf.HkdfSha256Okm (:owned) (:opaque)))

;: One direction of application traffic, eligible for a traffic update.
(defstruct TlsApplicationTraffic
  (:cleanup close-application-traffic)
  (secret hkdf.HkdfSha256Okm (:owned) (:opaque)))

;: Owns the client and server application traffic and the exporter master secret.
(defstruct TlsApplication
  (:cleanup close-application)
  (client TlsApplicationTraffic (:owned) (:opaque))
  (server TlsApplicationTraffic (:owned) (:opaque))
  (exporter hkdf.HkdfSha256Okm (:owned) (:opaque)))

;: Released application secrets in client, server, exporter order.
(defstruct TlsApplicationParts
  (:cleanup close-application-parts)
  (client TlsApplicationTraffic (:owned))
  (server TlsApplicationTraffic (:owned))
  (exporter hkdf.HkdfSha256Okm (:owned)))

;: Both fields are protected HKDF outputs. Their initialized lengths are
;: exactly 16 (AES-128 key) and 12 (static IV).
(defstruct TlsTrafficKeys
  (:cleanup close-traffic-keys)
  (key hkdf.HkdfSha256Okm (:owned) (:opaque))
  (iv hkdf.HkdfSha256Okm (:owned) (:opaque)))

;: One-time record-layer handoff. The underlying derived keys may also
;: be inspected by the schedule's unsafe test and crypto adapter routes.
(defstruct TlsHandshakeRecordKeys
  (:cleanup close-handshake-record-keys)
  (keys TlsTrafficKeys (:owned) (:opaque)))

;: Retire the raw AES key and transfer the static IV after installation.
(unsafe
  (define (take-traffic-iv [keys : TlsTrafficKeys]) : hkdf.HkdfSha256Okm
    (match keys
      [(TlsTrafficKeys key iv)
        (hkdf.close-okm key)
        iv])))

;: The record adapter consumes a one-time handshake handoff to install it.
(unsafe
  (define (open-handshake-record-keys [handoff : TlsHandshakeRecordKeys]) : TlsTrafficKeys
    handoff.keys))

;: Explicit owned inputs let the transition take over a cleanup obligation.
;: The call macros below construct these values at the move site.
(defstruct TlsApplicationInput
  (:cleanup close-application-input)
  (state TlsHandshake (:owned)))

;: Transfers the old application traffic owner into the update operation.
(defstruct TlsUpdateInput
  (:cleanup close-update-input)
  (traffic TlsApplicationTraffic (:owned)))

;: Transfers the remaining handshake owner into client Finished generation.
(defstruct TlsClientFinishedInput
  (:cleanup close-client-finished-input)
  (state TlsClientHandshake (:owned)))

;: Owns an exact-length HKDF output on success.
(defenum TlsExpandResult
  (:cleanup close-expand-result)
  (:must-use)
  (OkExpand hkdf.HkdfSha256Okm (:owned))
  (ErrExpand TlsScheduleError))

;: Owns a SHA-256 pseudorandom key on success.
(defenum TlsExtractResult
  (:cleanup close-extract-result)
  (:must-use)
  (OkExtract hkdf.HkdfSha256Prk (:owned))
  (ErrExtract TlsScheduleError))

;: Owns the initial handshake schedule on success.
(defenum TlsHandshakeResult
  (:cleanup close-handshake-result)
  (:must-use)
  (OkHandshake TlsHandshake (:owned))
  (ErrHandshake TlsScheduleError))

;: Owns the new application and pending client Finished state, or the input on rejection.
(defenum TlsApplicationTransition
  (:cleanup close-application-transition)
  (:must-use)
  (ApplicationReady TlsClientHandshake (:owned) TlsApplication (:owned))
  (ApplicationRejected TlsScheduleError TlsHandshake (:owned)))

;: Owns the successor traffic secret, or the original owner on rejection.
(defenum TlsUpdateResult
  (:cleanup close-update-result)
  (:must-use)
  (TrafficUpdated TlsApplicationTraffic (:owned))
  (TrafficUpdateRejected TlsScheduleError TlsApplicationTraffic (:owned)))

;: Owns an AES-128 key and IV on success.
(defenum TlsKeysResult
  (:cleanup close-keys-result)
  (:must-use)
  (OkKeys TlsTrafficKeys (:owned))
  (ErrKeys TlsScheduleError))

;: Exactly one record installation is available per handshake direction.
(defenum TlsHandshakeRecordKeysResult
  (:cleanup close-handshake-record-keys-result)
  (:must-use)
  (HandshakeRecordKeysReady TlsHandshakeRecordKeys (:owned))
  (HandshakeRecordKeysRejected TlsScheduleError))

;: A public SHA-256 digest or a boundary or hash error.
(defenum TlsDigestResult
  (:must-use)
  (OkDigest sha.Sha256Digest)
  (ErrDigest TlsScheduleError))

;: Owns the HMAC state prepared with the Finished key and transcript digest.
(defenum TlsFinishedStateResult
  (:cleanup close-finished-state-result)
  (:must-use)
  (OkFinishedState hmac.HmacSha256State (:owned))
  (ErrFinishedState TlsScheduleError))

;: Public Finished verify_data or an error.
(defenum TlsTagResult
  (:must-use)
  (OkTag hmac.HmacSha256Tag)
  (ErrTag TlsScheduleError))

;: A complete Finished comparison or a validation error.
(defenum TlsVerifyResult
  (:must-use)
  (OkVerify bool)
  (ErrVerify TlsScheduleError))

;: Public client verify_data, or the pending handshake owner on rejection.
(defenum TlsClientFinishedResult
  (:cleanup close-client-finished-result)
  (:must-use)
  (ClientFinishedReady hmac.HmacSha256Tag)
  (ClientFinishedRejected TlsScheduleError TlsClientHandshake (:owned)))

;: Validate the TLS vector lengths and the caller's HKDF budgets before
;: allocating output. The public HkdfLabel occupies at most 514 stack bytes.
(unsafe
  (define (expand-label-key
    [read-key : secret.SecretReadResult]
    [label : (& label bytes)]
    [context : (& context bytes)]
    [length : i64]
    [limits : hkdf.HkdfSha256Limits]) : TlsExpandResult
    (let
      [label-length : i64 (buf.bytes-length label)]
      [context-length : i64 (buf.bytes-length context)]
      (unless
        (and (>= label-length 1) (<= label-length 249))
        (return (ErrExpand (BadLabelLength label-length))))
      (unless
        (and (>= context-length 0) (<= context-length 255))
        (return (ErrExpand (BadContextLength context-length))))
      (unless
        (and (>= length 0) (<= length 8160))
        (return (ErrExpand (BadOutputLength length))))
      (let
        [info-length : i64 (+ 10 (+ label-length context-length))]
        [key : (Ptr u8)
          (match read-key
            [(SecretReadErr error)
              (match (hkdf.expand-plan info-length length (& limits))
                [(HkdfSha256PlanErr invalid)
                  (return (ErrExpand (ScheduleHkdfError invalid)))]
                [(HkdfSha256PlanOk _)
                  (return (ErrExpand (ScheduleSecretError error)))])]
            [(SecretReadOk value) value])]
        [info : (Array u8 514) (make-array u8 514)]
        (set! (array-ref info 0) (cast (/ length 256) : u8))
        (set! (array-ref info 1) (cast (% length 256) : u8))
        (set! (array-ref info 2) (cast (+ 6 label-length) : u8))
        (for [index (iterator.range 0 6)]
          (set!
            (array-ref info (+ 3 index))
            (buf.bytes-ref (buf.str-as-bytes "tls13 ") index)))
        (for [index (iterator.range 0 label-length)]
          (set! (array-ref info (+ 9 index)) (buf.bytes-ref label index)))
        (set! (array-ref info (+ 9 label-length)) (cast context-length : u8))
        (for [index (iterator.range 0 context-length)]
          (set!
            (array-ref info (+ (+ 10 label-length) index))
            (buf.bytes-ref context index)))
        (match (unsafe
          (hkdf.expand-from-pointer
            key
            (__tl_bytes-view info 0 info-length)
            length
            limits))
          [(HkdfSha256ExpandErr error) (ErrExpand (ScheduleHkdfError error))]
          [(HkdfSha256ExpandOk value) (OkExpand value)])))))

;: RFC 9846 HKDF-Expand-Label with explicit output and work limits.
(define (expand-label
  [prk : (& prk hkdf.HkdfSha256Prk)]
  [label : (& label bytes)]
  [context : (& context bytes)]
  [length : i64]
  [limits : hkdf.HkdfSha256Limits]) : TlsExpandResult
  (unsafe
    (expand-label-key (hkdf.prk-read-pointer prk) label context length limits)))

;: Internal schedule labels use one SHA-256 block and exact per-call budgets.
(define (label-limits [label-bytes : i64] [context-bytes : i64] [length : i64]) : hkdf.HkdfSha256Limits
  (let
    [info-length : i64 (+ 10 (+ label-bytes context-bytes))]
    (hkdf.HkdfSha256Limits
      0
      0
      info-length
      length
      0
      (+ info-length 1)
      (hmac.HmacSha256Limits 32 (+ info-length 1)))))

;: RFC 9846 Derive-Secret. The supplied digest is the public hash of Messages.
;: Protocol transitions below require transcript snapshots at their own tags.
(define (derive-secret
  [prk : (& prk hkdf.HkdfSha256Prk)]
  [label : (& label bytes)]
  [digest : (& digest sha.Sha256Digest)]) : TlsExpandResult
  (let
    [hash : (Array u8 32) (sha.digest-bytes digest)]
    (expand-label
      prk
      label
      (__tl_bytes-view hash 0 32)
      32
      (label-limits (buf.bytes-length label) 32 32))))

;: Check the entire initialized size before borrowing a schedule output.
(unsafe
  (define (read-secret [value : (& value hkdf.HkdfSha256Okm)] [length : i64]) : secret.SecretReadResult
    (let
      [actual : i64 (hkdf.okm-length value)]
      (if (= actual length)
        (unsafe
          (hkdf.okm-read-pointer value 0 length))
        (secret.SecretReadErr (secret.SecretLengthMismatch length actual))))))

;: Record consumers may borrow exact key/IV bytes for immediate installation.
;: Each returned pointer requires the corresponding keys owner to remain live.
(unsafe
  (define (traffic-key-pointer [keys : (& keys TlsTrafficKeys)]) : secret.SecretReadResult
    (unsafe
      (read-secret (& keys.key) 16))))

(unsafe
  (define (traffic-iv-pointer [keys : (& keys TlsTrafficKeys)]) : secret.SecretReadResult
    (unsafe
      (read-secret (& keys.iv) 12))))

;: Expand with an exact 32-byte TLS HKDF output as the next expansion key.
(define (expand-output
  [value : (& value hkdf.HkdfSha256Okm)]
  [label : (& label bytes)]
  [context : (& context bytes)]
  [length : i64]
  [limits : hkdf.HkdfSha256Limits]) : TlsExpandResult
  (unsafe
    (expand-label-key (read-secret value 32) label context length limits)))

;: Apply a single-block schedule label with an empty context.
(define (expand-empty
  [value : (& value hkdf.HkdfSha256Okm)]
  [label : (& label bytes)]
  [length : i64]) : TlsExpandResult
  (expand-output
    value
    label
    (buf.str-as-bytes "")
    length
    (label-limits (buf.bytes-length label) 0 length)))

(unsafe
  (define (extract-key [salt : (Ptr u8)] [ikm : (Ptr u8)]) : TlsExtractResult
    (let
      [limits : hkdf.HkdfSha256Limits
        (hkdf.HkdfSha256Limits 32 32 0 0 64 0 (hmac.HmacSha256Limits 32 32))]
      (match (hkdf.extract-preflight 32 32 (& limits))
        [(HkdfSha256Err error) (return (ErrExtract (ScheduleHkdfError error)))]
        [(HkdfSha256Ok) unit])
      (match (unsafe
        (hkdf.extract-worker salt 32 ikm 32 limits))
        [(HkdfSha256ExtractErr error) (ErrExtract (ScheduleHkdfError error))]
        [(HkdfSha256ExtractOk value) (OkExtract value)]))))

;: Extract the no-PSK early secret from a 32-byte zero salt and input.
(define (early-secret) : TlsExtractResult
  (let
    [zeros : (Array u8 32) (make-array u8 32)]
    [source : (Ptr u8)
      (unsafe
        (buf.bytes-data (__tl_bytes-view zeros 0 32)))]
    (unsafe
      (extract-key source source))))

;: Compute the transcript digest for derivation with no handshake messages.
(define (empty-hash) : TlsDigestResult
  (match (sha.digest (buf.str-as-bytes ""))
    [(Sha256FinalizeErr error) (ErrDigest (ScheduleHashError error))]
    [(Sha256FinalizeOk value) (OkDigest value)]))

;: Derive the next Extract salt with the empty transcript digest.
(define (derived-salt [prk : (& prk hkdf.HkdfSha256Prk)]) : TlsExpandResult
  (let
    [empty : sha.Sha256Digest (try (empty-hash))]
    (derive-secret prk (buf.str-as-bytes "derived") (& empty))))

(unsafe
  (define (extract-derived
    [salt : (& salt hkdf.HkdfSha256Okm)]
    [ikm : (Ptr u8)]) : TlsExtractResult
    (match (unsafe
      (read-secret salt 32))
      [(SecretReadErr error) (ErrExtract (ScheduleSecretError error))]
      [(SecretReadOk key)
        (unsafe
          (extract-key key ikm))])))

(unsafe
  (define (handshake-secret [ikm : (Ptr u8)]) : TlsExtractResult
    (with
      ([early (try (early-secret)) hkdf.close-prk]
        [salt (try (derived-salt (& early))) hkdf.close-okm])
      (unsafe
        (extract-derived (& salt) ikm)))))

;: Extract the master secret from the handshake-derived salt and zero input.
(define (master-secret [handshake : (& handshake hkdf.HkdfSha256Prk)]) : TlsExtractResult
  (with
    ([salt (try (derived-salt handshake)) hkdf.close-okm])
    (let
      [zeros : (Array u8 32) (make-array u8 32)]
      (unsafe
        (extract-derived (& salt) (buf.bytes-data (__tl_bytes-view zeros 0 32)))))))

(unsafe
  (define (boundary-hash
    [hash : (Ptr transcript.TlsTranscriptHash)]
    [expected : transcript.TlsTranscriptBoundary]) : TlsDigestResult
    (match (unsafe
      (transcript.boundary-digest hash expected))
      [(TlsTranscriptDigestOk value) (OkDigest value)]
      [(TlsTranscriptDigestErr error)
        (ErrDigest (ScheduleTranscriptError error))])))

;: Begin a no-PSK schedule with an exact 32-byte P-256 or X25519 shared
;: secret and a ThroughServerHello snapshot from the live transcript arena.
(unsafe
  (define (start-handshake
    [shared : (& shared secret.SecretBytes)]
    [through-server-hello : (Ptr transcript.TlsTranscriptHash)]) : TlsHandshakeResult
    (let
      [length : i64 (secret.bytes-length shared)]
      (unless (= length 32) (return (ErrHandshake (BadSharedLength length))))
      (let
        [hash : sha.Sha256Digest
          (try
            (unsafe
              (boundary-hash
                through-server-hello
                (transcript.ThroughServerHello))))]
        [ikm : (Ptr u8)
          (match (unsafe
            (secret.bytes-read-pointer shared 0 32))
            [(SecretReadErr error)
              (return (ErrHandshake (ScheduleSecretError error)))]
            [(SecretReadOk value) value])]
        (with
          ([handshake
              (try
                (unsafe
                  (handshake-secret ikm)))
              hkdf.close-prk])
          (let
            [client : hkdf.HkdfSha256Okm
              (try
                (derive-secret
                  (& handshake)
                  (buf.str-as-bytes "c hs traffic")
                  (& hash)))]
            (match (derive-secret
              (& handshake)
              (buf.str-as-bytes "s hs traffic")
              (& hash))
              [(ErrExpand error)
                (hkdf.close-okm client)
                (ErrHandshake error)]
              [(OkExpand server)
                (match (master-secret (& handshake))
                  [(ErrExtract error)
                    (hkdf.close-okm server)
                    (hkdf.close-okm client)
                    (ErrHandshake error)]
                  [(OkExtract master)
                    (OkHandshake
                      (TlsHandshake client server master false false))])])))))))

;: Advance at ThroughServerFinished, after the caller authenticates the
;: server's Finished. The separate client owner survives for its Finished.
;: The snapshot must originate from the live transcript arena.
(unsafe
  (define (advance-application-input
    [input : TlsApplicationInput]
    [through-server-finished : (Ptr transcript.TlsTranscriptHash)]) : TlsApplicationTransition
    (match (unsafe
      (boundary-hash through-server-finished (transcript.ThroughServerFinished)))
      [(ErrDigest error) (ApplicationRejected error input.state)]
      [(OkDigest hash)
        (match (derive-secret
          (& input.state.master)
          (buf.str-as-bytes "c ap traffic")
          (& hash))
          [(ErrExpand error) (ApplicationRejected error input.state)]
          [(OkExpand client)
            (match (derive-secret
              (& input.state.master)
              (buf.str-as-bytes "s ap traffic")
              (& hash))
              [(ErrExpand error)
                (hkdf.close-okm client)
                (ApplicationRejected error input.state)]
              [(OkExpand server)
                (match (derive-secret
                  (& input.state.master)
                  (buf.str-as-bytes "exp master")
                  (& hash))
                  [(ErrExpand error)
                    (hkdf.close-okm server)
                    (hkdf.close-okm client)
                    (ApplicationRejected error input.state)]
                  [(OkExpand exporter)
                    (match input.state
                      [(TlsHandshake pending retired-server master _ _)
                        (hkdf.close-prk master)
                        (hkdf.close-okm retired-server)
                        (ApplicationReady
                          (TlsClientHandshake pending)
                          (TlsApplication
                            (TlsApplicationTraffic client)
                            (TlsApplicationTraffic server)
                            exporter))])])])])])))

;: Move a handshake owner into the transition using the ThroughServerFinished snapshot.
(defmacro (advance-application [state : Expr] [snapshot : Expr]) : TlsApplicationTransition
  `(advance-application-input (TlsApplicationInput ,state) ,snapshot))

;: Consume the application owner and transfer its three cleanup obligations.
(define (into-application-parts [state : TlsApplication]) : TlsApplicationParts
  (match state
    [(TlsApplication client server exporter)
      (TlsApplicationParts client server exporter)]))

;: Derive an AES-128 key and IV from an exact SHA-256 traffic secret.
(define (traffic-keys [traffic : (& traffic hkdf.HkdfSha256Okm)]) : TlsKeysResult
  (let
    [key : hkdf.HkdfSha256Okm
      (try (expand-empty traffic (buf.str-as-bytes "key") 16))]
    (match (expand-empty traffic (buf.str-as-bytes "iv") 12)
      [(ErrExpand error)
        (hkdf.close-okm key)
        (ErrKeys error)]
      [(OkExpand iv) (OkKeys (TlsTrafficKeys key iv))])))

;: Borrow the client handshake traffic secret to derive write key material.
(define (client-handshake-keys [state : (& state TlsHandshake)]) : TlsKeysResult
  (traffic-keys (& state.client)))

;: Borrow the server handshake traffic secret to derive read key material.
(define (server-handshake-keys [state : (& state TlsHandshake)]) : TlsKeysResult
  (traffic-keys (& state.server)))

;: Issue the client-direction record handoff once from this schedule.
(define (take-client-handshake-keys! [state : (&mut TlsHandshake)]) : TlsHandshakeRecordKeysResult
  (when
    state.client-keys-taken
    (return (HandshakeRecordKeysRejected (HandshakeRecordKeysTaken))))
  (match (client-handshake-keys state)
    [(ErrKeys error) (HandshakeRecordKeysRejected error)]
    [(OkKeys keys)
      (set! state.client-keys-taken true)
      (HandshakeRecordKeysReady (TlsHandshakeRecordKeys keys))]))

;: Issue the server-direction record handoff once from this schedule.
(define (take-server-handshake-keys! [state : (&mut TlsHandshake)]) : TlsHandshakeRecordKeysResult
  (when
    state.server-keys-taken
    (return (HandshakeRecordKeysRejected (HandshakeRecordKeysTaken))))
  (match (server-handshake-keys state)
    [(ErrKeys error) (HandshakeRecordKeysRejected error)]
    [(OkKeys keys)
      (set! state.server-keys-taken true)
      (HandshakeRecordKeysReady (TlsHandshakeRecordKeys keys))]))

;: Borrow an application traffic secret to derive its key and IV.
(define (application-keys [traffic : (& traffic TlsApplicationTraffic)]) : TlsKeysResult
  (traffic-keys (& traffic.secret)))

;: Staged successor for a record adapter, or a schedule error.
(defenum TlsStagedTrafficResult
  (:cleanup close-staged-traffic-result)
  (:must-use)
  (StagedTraffic TlsApplicationTraffic (:owned))
  (StageTrafficFailed TlsScheduleError))

;: Stage the next traffic generation while the old one is still needed
;: for the KeyUpdate record. The adapter owns retirement and sequencing.
(unsafe
  (define (stage-traffic-update [traffic : (& traffic TlsApplicationTraffic)]) : TlsStagedTrafficResult
    (match (expand-empty (& traffic.secret) (buf.str-as-bytes "traffic upd") 32)
      [(ErrExpand error) (StageTrafficFailed error)]
      [(OkExpand value) (StagedTraffic (TlsApplicationTraffic value))])))

;: On success, retire the former application traffic secret before returning
;: its successor. Preserve the input owner on error.
(define (update-traffic-input [input : TlsUpdateInput]) : TlsUpdateResult
  (match (unsafe
    (stage-traffic-update (& input.traffic)))
    [(StageTrafficFailed error) (TrafficUpdateRejected error input.traffic)]
    [(StagedTraffic next)
      (close-update-input input)
      (TrafficUpdated next)]))

;: Move an application traffic owner to its next secret generation.
(defmacro (update-traffic [traffic : Expr]) : TlsUpdateResult
  `(update-traffic-input (TlsUpdateInput ,traffic)))

;: Derive a 32-byte Finished key with an empty context.
(define (finished-key [traffic : (& traffic hkdf.HkdfSha256Okm)]) : TlsExpandResult
  (expand-empty traffic (buf.str-as-bytes "finished") 32))

;: Create a keyed HMAC state with exactly one transcript hash already fed.
;: Close the finished key as soon as the HMAC has absorbed it.
(define (finished-state
  [traffic : (& traffic hkdf.HkdfSha256Okm)]
  [digest : (& digest sha.Sha256Digest)]) : TlsFinishedStateResult
  (with
    ([key (try (finished-key traffic)) hkdf.close-okm])
    (let
      [source : (Ptr u8)
        (match (unsafe
          (read-secret (& key) 32))
          [(SecretReadErr error)
            (return (ErrFinishedState (ScheduleSecretError error)))]
          [(SecretReadOk value) value])]
      [hash : (Array u8 32) (sha.digest-bytes digest)]
      (match (unsafe
        (hmac.new-from-pointer source 32 (hmac.HmacSha256Limits 32 32)))
        [(HmacSha256NewErr error) (ErrFinishedState (ScheduleHmacError error))]
        [(HmacSha256NewOk value)
          (match (hmac.update! (&mut value) (__tl_bytes-view hash 0 32))
            [(HmacSha256Err error)
              (hmac.close value)
              (ErrFinishedState (ScheduleHmacError error))]
            [(HmacSha256Ok) (OkFinishedState value)])]))))

;: Authenticate exactly 32 received verify_data bytes against the
;: BeforeServerFinished snapshot from the live transcript arena.
(unsafe
  (define (verify-server-finished
    [state : (& state TlsHandshake)]
    [before-server-finished : (Ptr transcript.TlsTranscriptHash)]
    [expected : (& expected bytes)]) : TlsVerifyResult
    (let
      [length : i64 (buf.bytes-length expected)]
      (unless (= length 32) (return (ErrVerify (BadFinishedLength length))))
      (let
        [hash : sha.Sha256Digest
          (try
            (unsafe
              (boundary-hash
                before-server-finished
                (transcript.BeforeServerFinished))))]
        (with
          ([active (try (finished-state (& state.server) (& hash))) hmac.close])
          (match (hmac.verify! (&mut active) expected)
            [(HmacSha256VerifyOk valid) (OkVerify valid)]
            [(HmacSha256VerifyErr error) (ErrVerify (ScheduleHmacError error))]))))))

;: Compute public Finished verify_data using the supplied traffic secret and digest.
(define (finished-tag
  [traffic : (& traffic hkdf.HkdfSha256Okm)]
  [digest : (& digest sha.Sha256Digest)]) : TlsTagResult
  (with
    ([active (try (finished-state traffic digest)) hmac.close])
    (match (hmac.finalize! (&mut active))
      [(HmacSha256TagOk value) (OkTag value)]
      [(HmacSha256TagErr error) (ErrTag (ScheduleHmacError error))])))

;: Generate client verify_data at BeforeClientFinished, then erase the last
;: handshake traffic secret. The snapshot belongs to the live transcript arena.
(unsafe
  (define (client-finished-input
    [input : TlsClientFinishedInput]
    [before-client-finished : (Ptr transcript.TlsTranscriptHash)]) : TlsClientFinishedResult
    (match (unsafe
      (boundary-hash before-client-finished (transcript.BeforeClientFinished)))
      [(ErrDigest error) (ClientFinishedRejected error input.state)]
      [(OkDigest hash)
        (match (finished-tag (& input.state.traffic) (& hash))
          [(ErrTag error) (ClientFinishedRejected error input.state)]
          [(OkTag value)
            (close-client-finished-input input)
            (ClientFinishedReady value)])])))

;: Move the pending client owner using the BeforeClientFinished snapshot.
(defmacro (client-finished [state : Expr] [snapshot : Expr]) : TlsClientFinishedResult
  `(client-finished-input (TlsClientFinishedInput ,state) ,snapshot))

;; RFC 8448 sections 3 and 5, in wire order and without record headers.
;; RFC 8448 does not trace KeyUpdate. Its application traffic secrets seed
;; the two one-block RFC 9846 expansions independently pinned below.
(cfg test (import stdlib.io))
(cfg test (import stdlib.net.tls_wire as wire))
(cfg test (import stdlib.test))

(cfg
  test
  (defstruct TraceVectors
    (shared String)
    (early String)
    (early-derived String)
    (handshake String)
    (handshake-derived String)
    (master String)
    (client-handshake String)
    (server-handshake String)
    (client-application String)
    (server-application String)
    (exporter String)
    (client-finished-key String)
    (server-finished-key String)
    (client-finished String)
    (server-finished String)
    (client-handshake-key String)
    (client-handshake-iv String)
    (server-handshake-key String)
    (server-handshake-iv String)
    (client-application-key String)
    (client-application-iv String)
    (server-application-key String)
    (server-application-iv String)
    (client-update String)
    (server-update String)))

(cfg
  test
  (define (hex-bytes [hex : (& hex str)]) : buf.ByteBuf
    (let
      [view : (& hex bytes) (buf.str-as-bytes hex)]
      [out : buf.ByteBuf (buf.with-capacity (/ (buf.bytes-length view) 2))]
      [index : i64 0]
      (while (< index (buf.bytes-length view))
        (set!
          out
          (buf.push
            out
            (cast
              (+
                (* 16 (wire.hex-digit (wire.read-be view index 1)))
                (wire.hex-digit (wire.read-be view (+ index 1) 1)))
              : u8)))
        (set! index (+ index 2)))
      out)))

(cfg
  test
  (define (append-frame
    [state : (&mut state transcript.TlsTranscript)]
    [frame : (& frame str)]
    [retry : bool]) : unit
    (let
      [bytes : buf.ByteBuf (hex-bytes frame)]
      [reader : wire.TlsHandshakeReader
        (wire.handshake-reader-new (wire.default-limits))]
      (match (wire.handshake-reader-feed!
        (&mut reader)
        (buf.as-bytes (& bytes)))
        [(TlsWireOk) unit]
        [_ (io.panic "RFC 8448 frame exceeds wire limits")])
      (match (wire.handshake-reader-next! (&mut reader))
        [(TlsHandshakeReady _ _) unit]
        [_ (io.panic "RFC 8448 frame must be complete")])
      (match (if retry
        (transcript.hello-retry! state (& reader))
        (transcript.absorb! state (& reader)))
        [(TlsTranscriptOk) unit]
        [_ (io.panic "RFC 8448 frame refused by transcript")]))))

(cfg
  test
  (define (new-transcript) : transcript.TlsTranscript
    (match (transcript.new (transcript.default-limits))
      [(TlsTranscriptNewOk result) result]
      [_ (io.panic "transcript construction failed")])))

(cfg
  test
  (define (snapshot
    [state : (& state transcript.TlsTranscript)]
    [boundary : transcript.TlsTranscriptBoundary]) : (Ptr
      transcript.TlsTranscriptHash)
    (match (transcript.snapshot-boundary state boundary)
      [(TlsTranscriptHashOk value) value]
      [_ (io.panic "RFC 8448 snapshot failed")])))

(cfg
  test
  (define (read-pointer [result : secret.SecretReadResult]) : (Ptr u8)
    (match result
      [(SecretReadOk pointer) pointer]
      [_ (io.panic "secret pointer read failed")])))

(cfg
  test
  (define (assert-secret
    [data : secret.SecretReadResult]
    [hex : (& hex str)]
    [message : String]) : unit
    (let
      [expected : buf.ByteBuf (hex-bytes hex)]
      [view : (& expected bytes) (buf.as-bytes (& expected))]
      [source : (Ptr u8) (read-pointer data)]
      (test.assert-true
        (=
          (unsafe
            (secret.difference-bits
              source
              (buf.bytes-data view)
              (buf.bytes-length view)))
          (cast 0 : u64))
        message))))

;: Lifecycle probe. Callers hold the arena containing the captured address
;: across close; this observes wiped backing storage after it stops being live.
(cfg
  test
  (unsafe
    (define (assert-wiped [address : (Ptr u8)] [count : i64] [message : String]) : unit
      (let
        [index : i64 0]
        [aggregate : u8 (cast 0 : u8)]
        (while (< index count)
          (set!
            aggregate
            (bit-or
              aggregate
              (unsafe
                (ptr-read (ptr-offset address index)))))
          (set! index (+ index 1)))
        (test.assert-true (= aggregate (cast 0 : u8)) message)))))

(cfg
  test
  (define (require-expand [result : TlsExpandResult]) : hkdf.HkdfSha256Okm
    (match result
      [(OkExpand value) value]
      [_ (io.panic "TLS expansion failed")])))

(cfg
  test
  (define (require-extract [result : TlsExtractResult]) : hkdf.HkdfSha256Prk
    (match result
      [(OkExtract value) value]
      [_ (io.panic "TLS extraction failed")])))

(cfg
  test
  (define (verify-intermediates
    [shared : (& shared secret.SecretBytes)]
    [vectors : (& vectors TraceVectors)]) : unit
    (with
      ([early (require-extract (early-secret)) hkdf.close-prk]
        [early-derived (require-expand (derived-salt (& early))) hkdf.close-okm]
        [handshake
          (require-extract
            (unsafe
              (handshake-secret
                (read-pointer (secret.bytes-read-pointer shared 0 32)))))
          hkdf.close-prk]
        [handshake-derived
          (require-expand (derived-salt (& handshake)))
          hkdf.close-okm])
      (assert-secret
        (unsafe
          (hkdf.prk-read-pointer (& early)))
        (& vectors.early)
        "early secret")
      (assert-secret
        (unsafe
          (read-secret (& early-derived) 32))
        (& vectors.early-derived)
        "early derived salt")
      (assert-secret
        (unsafe
          (hkdf.prk-read-pointer (& handshake)))
        (& vectors.handshake)
        "handshake secret")
      (assert-secret
        (unsafe
          (read-secret (& handshake-derived) 32))
        (& vectors.handshake-derived)
        "handshake derived salt"))))

(cfg
  test
  (define (check-keys
    [result : TlsKeysResult]
    [key : (& key str)]
    [iv : (& iv str)]) : unit
    (match result
      [(OkKeys value)
        (assert-secret
          (unsafe
            (traffic-key-pointer (& value)))
          key
          "AES-128 traffic key")
        (assert-secret
          (unsafe
            (traffic-iv-pointer (& value)))
          iv
          "static traffic IV")
        (let
          [key-address : (Ptr u8)
            (read-pointer
              (unsafe
                (traffic-key-pointer (& value))))]
          [iv-address : (Ptr u8)
            (read-pointer
              (unsafe
                (traffic-iv-pointer (& value))))]
          (close-traffic-keys value)
          (unsafe
            (assert-wiped key-address 16 "retired key")
            (assert-wiped iv-address 12 "retired IV")))]
      [_ (io.panic "TLS traffic keys failed")])))

(cfg
  test
  (define (check-update [traffic : TlsApplicationTraffic] [hex : (& hex str)]) : unit
    (let
      [retired : (Ptr u8)
        (read-pointer
          (unsafe
            (read-secret (& traffic.secret) 32)))]
      (match (expand-output
        (& traffic.secret)
        (buf.str-as-bytes "traffic upd")
        (buf.str-as-bytes "")
        32
        (hkdf.HkdfSha256Limits 0 0 21 32 0 21 (hmac.HmacSha256Limits 32 22)))
        [(ErrExpand (ScheduleHkdfError (HkdfSha256ExpandWorkLimit 22 21))) unit]
        [_ (io.panic "traffic expansion accepted insufficient work")])
      (match (update-traffic traffic)
        [(TrafficUpdated next)
          (assert-secret
            (unsafe
              (read-secret (& next.secret) 32))
            hex
            "updated traffic secret")
          (unsafe
            (assert-wiped retired 32 "old application traffic wiped"))
          (close-application-traffic next)]
        [(TrafficUpdateRejected _ reusable)
          (close-application-traffic reusable)
          (io.panic "traffic update failed")]))))

(cfg
  test
  (unsafe
    (define (check-finished
      [state : (& state TlsHandshake)]
      [hash : (Ptr transcript.TlsTranscriptHash)]
      [wrong : (Ptr transcript.TlsTranscriptHash)]
      [vectors : (& vectors TraceVectors)]) : unit
      (with
        ([client-key
            (require-expand (finished-key (& state.client)))
            hkdf.close-okm]
          [server-key
            (require-expand (finished-key (& state.server)))
            hkdf.close-okm])
        (assert-secret
          (unsafe
            (read-secret (& client-key) 32))
          (& vectors.client-finished-key)
          "client Finished key")
        (assert-secret
          (unsafe
            (read-secret (& server-key) 32))
          (& vectors.server-finished-key)
          "server Finished key"))
      (let
        [expected : buf.ByteBuf (hex-bytes (& vectors.server-finished))]
        (match (unsafe
          (verify-server-finished state wrong (buf.as-bytes (& expected))))
          [(ErrVerify
              (ScheduleTranscriptError (TlsTranscriptWrongBoundary _ _)))
            unit]
          [_ (io.panic "server Finished accepted the wrong boundary")])
        (match (unsafe
          (verify-server-finished
            state
            hash
            (buf.bytes-slice-view (buf.as-bytes (& expected)) 0 31)))
          [(ErrVerify (BadFinishedLength 31)) unit]
          [_ (io.panic "server Finished accepted a short tag")])
        (let
          [long : buf.ByteBuf
            (buf.push (hex-bytes (& vectors.server-finished)) (cast 0 : u8))]
          (match (unsafe
            (verify-server-finished state hash (buf.as-bytes (& long))))
            [(ErrVerify (BadFinishedLength 33)) unit]
            [_ (io.panic "server Finished accepted a long tag")]))
        (let
          [index : i64 0]
          (while (< index 32)
            (let
              [view : (&mut expected bytes) (buf.as-mut-bytes (&mut expected))]
              [original : u8 (buf.bytes-mut-ref view index)]
              (buf.bytes-set! view index (bit-xor original (cast 1 : u8)))
              (match (unsafe
                (verify-server-finished state hash (buf.as-bytes (& expected))))
                [(OkVerify false) unit]
                [_ (io.panic "mutated Finished byte was accepted")])
              (buf.bytes-set! (buf.as-mut-bytes (&mut expected)) index original))
            (set! index (+ index 1))))
        (match (unsafe
          (verify-server-finished state hash (buf.as-bytes (& expected))))
          [(OkVerify true) unit]
          [_ (io.panic "RFC 8448 server Finished did not verify")])))))

(cfg
  test
  (unsafe
    (define (start
      [shared : (& shared secret.SecretBytes)]
      [hash : (Ptr transcript.TlsTranscriptHash)]) : TlsHandshake
      (match (unsafe
        (start-handshake shared hash))
        [(OkHandshake value) value]
        [_ (io.panic "TLS handshake schedule failed")]))))

(cfg
  test
  (unsafe
    (define (reject-wrong-application
      [input : TlsApplicationInput]
      [hash : (Ptr transcript.TlsTranscriptHash)]) : TlsHandshake
      (match (unsafe
        (advance-application-input input hash))
        [(ApplicationRejected
          (ScheduleTranscriptError (TlsTranscriptWrongBoundary _ _))
          reusable)
          (test.assert-true
            (hkdf.prk-live? (& reusable.master))
            "rejected transition preserved master")
          reusable]
        [_ (io.panic "application schedule accepted wrong hash")]))))

(cfg
  test
  (unsafe
    (define (check-client-finished
      [state : TlsClientHandshake]
      [wrong : (Ptr transcript.TlsTranscriptHash)]
      [right : (Ptr transcript.TlsTranscriptHash)]
      [vectors : (& vectors TraceVectors)]) : unit
      (let
        [retired : (Ptr u8)
          (read-pointer
            (unsafe
              (read-secret (& state.traffic) 32)))]
        (match (unsafe
          (client-finished state wrong))
          [(ClientFinishedRejected
            (ScheduleTranscriptError (TlsTranscriptWrongBoundary _ _))
            reusable)
            (assert-secret
              (unsafe
                (read-secret (& reusable.traffic) 32))
              (& vectors.client-handshake)
              "rejected client transition preserved traffic")
            (match (unsafe
              (client-finished reusable right))
              [(ClientFinishedReady actual)
                (test.assert-string-eq
                  (& (hmac.to-hex (& actual)))
                  (& vectors.client-finished)
                  "client Finished verify_data")
                (unsafe
                  (assert-wiped retired 32 "client handshake traffic wiped"))]
              [_ (io.panic "client Finished generation failed")])]
          [_ (io.panic "client Finished accepted wrong hash")])))))

(cfg
  test
  (define (check-application
    [state : TlsApplication]
    [vectors : (& vectors TraceVectors)]) : unit
    (match (into-application-parts state)
      [(TlsApplicationParts client server exporter)
        (assert-secret
          (unsafe
            (read-secret (& client.secret) 32))
          (& vectors.client-application)
          "client application traffic")
        (assert-secret
          (unsafe
            (read-secret (& server.secret) 32))
          (& vectors.server-application)
          "server application traffic")
        (assert-secret
          (unsafe
            (read-secret (& exporter) 32))
          (& vectors.exporter)
          "exporter master secret")
        (check-keys
          (application-keys (& client))
          (& vectors.client-application-key)
          (& vectors.client-application-iv))
        (check-keys
          (application-keys (& server))
          (& vectors.server-application-key)
          (& vectors.server-application-iv))
        (check-update client (& vectors.client-update))
        (check-update server (& vectors.server-update))
        (hkdf.close-okm exporter)])))

(cfg
  test
  (define (run-trace [frames : (Array String 8)] [vectors : TraceVectors]) : unit
    (let
      [state : transcript.TlsTranscript (new-transcript)]
      [shared-bytes : buf.ByteBuf (hex-bytes (& vectors.shared))]
      [shared : secret.SecretBytes
        (match (secret.bytes-from-bytes (buf.as-bytes (& shared-bytes)) 32)
          [(SecretBytesOk value) value]
          [_ (io.panic "invalid RFC 8448 shared secret")])]
      (verify-intermediates (& shared) (& vectors))
      (append-frame (&mut state) (& (array-ref frames 0)) false)
      (let
        [wrong : (Ptr transcript.TlsTranscriptHash)
          (snapshot (& state) (transcript.ThroughClientHello))]
        (match (unsafe
          (start-handshake (& shared) wrong))
          [(ErrHandshake
              (ScheduleTranscriptError (TlsTranscriptWrongBoundary _ _)))
            unit]
          [_ (io.panic "handshake accepted wrong boundary")]))
      (when
        (> (string-length (& (array-ref frames 1))) 0)
        (append-frame (&mut state) (& (array-ref frames 1)) true)
        (append-frame (&mut state) (& (array-ref frames 2)) false))
      (append-frame (&mut state) (& (array-ref frames 3)) false)
      (let
        [server-hello : (Ptr transcript.TlsTranscriptHash)
          (snapshot (& state) (transcript.ThroughServerHello))]
        [_checked-lengths : unit
          (let
            [zeros : (Array u8 33) (make-array u8 33)]
            (for [count (iterator.range 31 34)]
              (when
                (!= count 32)
                (with
                  ([bad
                      (match (secret.bytes-from-bytes
                        (__tl_bytes-view zeros 0 count)
                        count)
                        [(SecretBytesOk value) value]
                        [_ (io.panic "invalid test owner")])
                      secret.close-bytes])
                  (match (unsafe
                    (start-handshake (& bad) server-hello))
                    [(ErrHandshake (BadSharedLength actual))
                      (test.assert-i64-eq
                        actual
                        count
                        "exact DHE shared length")]
                    [_ (io.panic "accepted a non-32-byte DHE input")])))))]
        [handshake : TlsHandshake
          (unsafe
            (start (& shared) server-hello))]
        [retired-server : (Ptr u8)
          (read-pointer
            (unsafe
              (read-secret (& handshake.server) 32)))]
        [retired-master : (Ptr u8)
          (read-pointer
            (unsafe
              (hkdf.prk-read-pointer (& handshake.master))))]
        (secret.close-bytes shared)
        (assert-secret
          (unsafe
            (hkdf.prk-read-pointer (& handshake.master)))
          (& vectors.master)
          "master secret")
        (assert-secret
          (unsafe
            (read-secret (& handshake.client) 32))
          (& vectors.client-handshake)
          "client handshake traffic")
        (assert-secret
          (unsafe
            (read-secret (& handshake.server) 32))
          (& vectors.server-handshake)
          "server handshake traffic")
        (check-keys
          (client-handshake-keys (& handshake))
          (& vectors.client-handshake-key)
          (& vectors.client-handshake-iv))
        (check-keys
          (server-handshake-keys (& handshake))
          (& vectors.server-handshake-key)
          (& vectors.server-handshake-iv))
        (append-frame (&mut state) (& (array-ref frames 4)) false)
        (append-frame (&mut state) (& (array-ref frames 5)) false)
        (append-frame (&mut state) (& (array-ref frames 6)) false)
        (let
          [before-finished : (Ptr transcript.TlsTranscriptHash)
            (snapshot (& state) (transcript.BeforeServerFinished))]
          (unsafe
            (check-finished
              (& handshake)
              before-finished
              server-hello
              (& vectors)))
          (append-frame (&mut state) (& (array-ref frames 7)) false)
          (let
            [server-finished : (Ptr transcript.TlsTranscriptHash)
              (snapshot (& state) (transcript.ThroughServerFinished))]
            [client-finished : (Ptr transcript.TlsTranscriptHash)
              (snapshot (& state) (transcript.BeforeClientFinished))]
            [reusable : TlsHandshake
              (unsafe
                (reject-wrong-application
                  (TlsApplicationInput handshake)
                  before-finished))]
            (match (unsafe
              (advance-application reusable server-finished))
              [(ApplicationReady pending application)
                (unsafe
                  (assert-wiped
                    retired-server
                    32
                    "server handshake traffic wiped")
                  (assert-wiped retired-master 32 "master secret wiped"))
                (unsafe
                  (check-client-finished
                    pending
                    server-finished
                    client-finished
                    (& vectors)))
                (check-application application (& vectors))]
              [_ (io.panic "application schedule failed")]))))
      (transcript.close! (&mut state)))))

(cfg
  test
  (define (rfc8448-server-certificate) : String
    "0b0001b9000001b50001b0308201ac30820115a003020102020102300d06092a864886f70d01010b0500300e310c300a06035504031303727361301e170d3136303733303031323335395a170d3236303733303031323335395a300e310c300a0603550403130372736130819f300d06092a864886f70d010101050003818d0030818902818100b4bb498f8279303d980836399b36c6988c0c68de55e1bdb826d3901a2461eafd2de49a91d015abbc9a95137ace6c1af19eaa6af98c7ced43120998e187a80ee0ccb0524b1b018c3e0b63264d449a6d38e22a5fda430846748030530ef0461c8ca9d9efbfae8ea6d1d03e2bd193eff0ab9a8002c47428a6d35a8d88d79f7f1e3f0203010001a31a301830090603551d1304023000300b0603551d0f0404030205a0300d06092a864886f70d01010b05000381810085aad2a0e5b9276b908c65f73a7267170618a54c5f8a7b337d2df7a594365417f2eae8f8a58c8f8172f9319cf36b7fd6c55b80f21a03015156726096fd335e5e67f2dbf102702e608ccae6bec1fc63a42a99be5c3eb7107c3c54e9b9eb2bd5203b1c3b84e0a8b2f759409ba3eac9d91d402dcc0cc8f8961229ac9187b42b4de10000"))

(test
  tls-schedule-rfc8448-simple
  (run-trace
    (array
      "010000c00303cb34ecb1e78163ba1c38c6dacb196a6dffa21a8d9912ec18a2ef6283024dece7000006130113031302010000910000000b0009000006736572766572ff01000100000a00140012001d0017001800190100010101020103010400230000003300260024001d002099381de560e4bd43d23d8e435a7dbafeb3c06e51c13cae4d5413691e529aaf2c002b0003020304000d0020001e040305030603020308040805080604010501060102010402050206020202002d00020101001c00024001"
      ""
      ""
      "020000560303a6af06a4121860dc5e6e60249cd34c95930c8ac5cb1434dac155772ed3e2692800130100002e00330024001d0020c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f002b00020304"
      "080000240022000a00140012001d00170018001901000101010201030104001c0002400100000000"
      (rfc8448-server-certificate)
      "0f000084080400805a747c5d88fa9bd2e55ab085a61015b7211f824cd484145ab3ff52f1fda8477b0b7abc90db78e2d33a5c141a078653fa6bef780c5ea248eeaaa785c4f394cab6d30bbe8d4859ee511f602957b15411ac027671459e46445c9ea58c181e818e95b8c3fb0bf3278409d3be152a3da5043e063dda65cdf5aea20d53dfacd42f74f3"
      "140000209b9b141d906337fbd2cbdce71df4deda4ab42c309572cb7fffee5454b78f0718")
    (TraceVectors
      "8bd4054fb55b9d63fdfbacf9f04b9f0d35e6d63f537563efd46272900f89492d"
      "33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a"
      "6f2615a108c702c5678f54fc9dbab69716c076189c48250cebeac3576c3611ba"
      "1dc826e93606aa6fdc0aadc12f741b01046aa6b99f691ed221a9f0ca043fbeac"
      "43de77e0c77713859a944db9db2590b53190a65b3ee2e4f12dd7a0bb7ce254b4"
      "18df06843d13a08bf2a449844c5f8a478001bc4d4c627984d5a41da8d0402919"
      "b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21"
      "b67b7d690cc16c4e75e54213cb2d37b4e9c912bcded9105d42befd59d391ad38"
      "9e40646ce79a7f9dc05af8889bce6552875afa0b06df0087f792ebb7c17504a5"
      "a11af9f05531f856ad47116b45a950328204b4f44bfb6b3a4b4f1f3fcb631643"
      "fe22f881176eda18eb8f44529e6792c50c9a3f89452f68d8ae311b4309d3cf50"
      "b80ad01015fb2f0bd65ff7d4da5d6bf83f84821d1f87fdc7d3c75b5a7b42d9c4"
      "008d3b66f816ea559f96b537e885c31fc068bf492c652f01f288a1d8cdc19fc8"
      "a8ec436d677634ae525ac1fcebe11a039ec17694fac6e98527b642f2edd5ce61"
      "9b9b141d906337fbd2cbdce71df4deda4ab42c309572cb7fffee5454b78f0718"
      "dbfaa693d1762c5b666af5d950258d01"
      "5bd3c71b836e0b76bb73265f"
      "3fce516009c21727d0f2e4e86ee403bc"
      "5d313eb2671276ee13000b30"
      "17422dda596ed5d9acd890e3c63f5051"
      "5b78923dee08579033e523d9"
      "9f02283b6c9c07efc26bb9f2ac92e356"
      "cf782b88dd83549aadf1e984"
      "fcdfcc72725aaee48bf64e4fd8b749cdbdbab39d90da0b26e2245ca6ea167207"
      "51921b8aa3001976eb401d0a4319a8516416a6c56001a357e5d162031e84f916")))

(test
  tls-schedule-rfc8448-retry
  (run-trace
    (array
      "010000b00303b0b1c5a5aa37c5919f2ed1d5c6fff7fcb7849716945a2b8cee9258a346677b6f000006130113031302010000810000000b0009000006736572766572ff01000100000a00080006001d00170018003300260024001d0020e8e8e3f3b93a25ed97a14a7dcacb8a272c6288e585c6484d05262fcad062ad1f002b0003020304000d0020001e040305030603020308040805080604010501060102010402050206020202002d00020101001c00024001"
      "020000ac0303cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c001301000084003300020017002c0074007271dcd04bb88bc3189119398a00000000eefafc76c146b823b096f8aacad365dd0030953f4edf625636e5f21bb2e23fcc654b1b5b40318d10d137abcbb87574e36e8a1f025f7dfa5d6e50781b5eda4aa15b0c8be778257d16aa3030e9e7841dd9e4c0342267e8ca0caf571fb2b7cff0f934b0002b00020304"
      "010001fc0303b0b1c5a5aa37c5919f2ed1d5c6fff7fcb7849716945a2b8cee9258a346677b6f000006130113031302010001cd0000000b0009000006736572766572ff01000100000a00080006001d001700180033004700450017004104a6da7392ec591e17abfd535964b99894d13befb221b3def2ebe3830eac8f0151812677c4d6d2237e85cf01d6910cfb83954e76ba7352830534159897e8065780002b0003020304000d0020001e040305030603020308040805080604010501060102010402050206020202002c0074007271dcd04bb88bc3189119398a00000000eefafc76c146b823b096f8aacad365dd0030953f4edf625636e5f21bb2e23fcc654b1b5b40318d10d137abcbb87574e36e8a1f025f7dfa5d6e50781b5eda4aa15b0c8be778257d16aa3030e9e7841dd9e4c0342267e8ca0caf571fb2b7cff0f934b0002d00020101001c00024001001500af00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
      "020000770303bb341d847fd789c47c387172dc0c9bf147fccacb5043d86ca4c598d3ff571b9800130100004f003300450017004104583e054b7a66672ae020ad9d2686fcc85b5ad41a134a0f03ee72b893052bd85b4c8de6776f5b04ac07d83540eab3e3d9c547bc6528c4317d294686093a6cad7d002b00020304"
      "080000180016000a0008000600170018001d001c0002400100000000"
      "0b0001b9000001b50001b0308201ac30820115a003020102020102300d06092a864886f70d01010b0500300e310c300a06035504031303727361301e170d3136303733303031323335395a170d3236303733303031323335395a300e310c300a0603550403130372736130819f300d06092a864886f70d010101050003818d0030818902818100b4bb498f8279303d980836399b36c6988c0c68de55e1bdb826d3901a2461eafd2de49a91d015abbc9a95137ace6c1af19eaa6af98c7ced43120998e187a80ee0ccb0524b1b018c3e0b63264d449a6d38e22a5fda430846748030530ef0461c8ca9d9efbfae8ea6d1d03e2bd193eff0ab9a8002c47428a6d35a8d88d79f7f1e3f0203010001a31a301830090603551d1304023000300b0603551d0f0404030205a0300d06092a864886f70d01010b05000381810085aad2a0e5b9276b908c65f73a7267170618a54c5f8a7b337d2df7a594365417f2eae8f8a58c8f8172f9319cf36b7fd6c55b80f21a03015156726096fd335e5e67f2dbf102702e608ccae6bec1fc63a42a99be5c3eb7107c3c54e9b9eb2bd5203b1c3b84e0a8b2f759409ba3eac9d91d402dcc0cc8f8961229ac9187b42b4de10000"
      "0f0000840804008033ab13d4462707231b5dcae6c8190b63d1dabc74f28c395370da0b07e5b83066d0246a31acd95df475bfd799a4a70d33ad93d3a317a9b2c0d237a5685b219e774112e391a247607d1aeff1bbd0a39f382ee1a5fe88ae99ec59228e6497e45d48ce275a6d5ef40d169fb6f9d33b052ed3dcdd6b5a48baafffbcb290128415bd38"
      "140000208863e6bfb0420a927fa27f34336a70ae426e968e3eb884945b96856dba3976d1")
    (TraceVectors
      "c142ce13ca11b5c2233652e63ad3d97844f1621fbfb9de69d547dc8fedeabeb4"
      "33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a"
      "6f2615a108c702c5678f54fc9dbab69716c076189c48250cebeac3576c3611ba"
      "ce022e5e6e81e50736d773f2d3adfce8220d049bf510f0dbfac927ef4243b148"
      "ad1cbcd3a0dc7053eeb3ed3a47901d16a9fc63a73c64beb567481a7dfb3a2cb3"
      "1131545d0baf79ddce9b87f06945781a57dd18ef378dcd2060f8f9a569027ed8"
      "158aa7ab8855073582b41d674b4055cabcc534728f659314861b4e08e2011566"
      "3403e781e2af7b6508da28574f6e95a1abf162de83a97927c37672a4a0cef8a1"
      "75ecf4b972525aa0dcd057c9944d4cd5d82671d8843141d7dc2a4ff15a21dc51"
      "5c74f87df04225db0f8209c9de6429e49435fdefa7cad61864874d12f31cfc8d"
      "7c06d3ae106a3a374ace4837b3985cac67780a6e2c5c04b58319d584df09d223"
      "81be4131fbb9b6f4471450846f74fd1e68c5224ba7c2a8677f5c53ad226fdc13"
      "e7f8bb3ea4b6c30c4710b3d09c3313658117e70b097e850368e2510ca5631f74"
      "23f52fdb0709a55bd7f79b991f25484087bcfd4d4380b12326a52a28b2e368e1"
      "8863e6bfb0420a927fa27f34336a70ae426e968e3eb884945b96856dba3976d1"
      "2f1f918663d590e7421149a29d94b0b6"
      "414d5485235e1a688793bd74"
      "4646bfac1712c426cd78d8a24a8a6f6b"
      "c7d395c08d62f297d13768ea"
      "a7eb2a0525eb4331d58fcbf9f7ca2e9c"
      "86e8be227c1bd2b3e39cb444"
      "f27a5d97bd25550c4823b0f3e5d29388"
      "0dd631f7b71cbbc797c35fe7"
      "c963fcef184a26c3b101b86b870e3427e66b99fd114b214f38c32824051947c3"
      "a8f43db59a1cb59deeb581a6608ba5998e251f645dbd2257ef0586fdd082d071")))

;: Exercise both inclusive TLS vector maxima and the independent HKDF work
;: budget. Failure leaves the original owner usable for a later expansion.
(test
  tls-schedule-label-limits
  (with
    ([prk (require-extract (early-secret)) hkdf.close-prk])
    (let
      [label : (Array u8 250) (make-array u8 250)]
      [context : (Array u8 256) (make-array u8 256)]
      [limits : hkdf.HkdfSha256Limits
        (hkdf.HkdfSha256Limits
          0
          0
          514
          8160
          0
          139453
          (hmac.HmacSha256Limits 32 547))]
      (match (expand-label
        (& prk)
        (__tl_bytes-view label 0 0)
        (__tl_bytes-view context 0 0)
        32
        limits)
        [(ErrExpand (BadLabelLength 0)) unit]
        [_ (io.panic "accepted an empty TLS label")])
      (match (expand-label
        (& prk)
        (__tl_bytes-view label 0 250)
        (__tl_bytes-view context 0 255)
        32
        limits)
        [(ErrExpand (BadLabelLength 250)) unit]
        [_ (io.panic "accepted an oversized TLS label")])
      (match (expand-label
        (& prk)
        (__tl_bytes-view label 0 249)
        (__tl_bytes-view context 0 256)
        32
        limits)
        [(ErrExpand (BadContextLength 256)) unit]
        [_ (io.panic "accepted an oversized TLS context")])
      (match (expand-label
        (& prk)
        (__tl_bytes-view label 0 249)
        (__tl_bytes-view context 0 255)
        -1
        limits)
        [(ErrExpand (BadOutputLength -1)) unit]
        [_ (io.panic "accepted a negative TLS output length")])
      (match (expand-label
        (& prk)
        (__tl_bytes-view label 0 249)
        (__tl_bytes-view context 0 255)
        8161
        limits)
        [(ErrExpand (BadOutputLength 8161)) unit]
        [_ (io.panic "accepted an output above the SHA-256 HKDF limit")])
      (set! limits.max-expand-work 139452)
      (match (expand-label
        (& prk)
        (__tl_bytes-view label 0 249)
        (__tl_bytes-view context 0 255)
        8160
        limits)
        [(ErrExpand
            (ScheduleHkdfError (HkdfSha256ExpandWorkLimit 139453 139452)))
          unit]
        [_ (io.panic "accepted an output over the HKDF work limit")])
      (set! limits.max-expand-work 139453)
      (with
        ([value
            (require-expand
              (expand-label
                (& prk)
                (__tl_bytes-view label 0 249)
                (__tl_bytes-view context 0 255)
                8160
                limits))
            hkdf.close-okm])
        (test.assert-i64-eq
          (hkdf.okm-length (& value))
          8160
          "maximal TLS label/context/output"))
      (with
        ([empty
            (require-expand
              (expand-label
                (& prk)
                (__tl_bytes-view label 0 1)
                (__tl_bytes-view context 0 0)
                0
                limits))
            hkdf.close-okm])
        (test.assert-i64-eq (hkdf.okm-length (& empty)) 0 "empty HKDF output")))))

;: A deterministic application-traffic owner for the record layer's internal
;: counter and lifecycle probes. The external record corpus uses RFC 8448.
(cfg
  test
  (define (record-test-traffic) : TlsApplicationTraffic
    (with
      ([prk (require-extract (early-secret)) hkdf.close-prk])
      (TlsApplicationTraffic
        (require-expand
          (expand-label
            (& prk)
            (buf.str-as-bytes "record fixture")
            (buf.str-as-bytes "")
            32
            (label-limits 14 0 32)))))))

(cfg
  test
  (unsafe
    (define (record-test-traffic-pointer [traffic : (& TlsApplicationTraffic)]) : (Ptr
        u8)
      (read-pointer
        (unsafe
          (read-secret (& traffic.secret) 32))))))