;# Open one caller-selected OpenSSH Ed25519 credential from armored bytes.
;# Supports clear keys and bcrypt/aes256-ctr. The passphrase callback transfers
;# one secret owner per unlock, and is called only for an admitted encrypted key.
;# Reuse both the caller's call control and an `Attempts` owner across retries.
;# Construct the allowance with `(attempts count)`. Each admitted callback
;# spends one attempt, including a decline or an empty passphrase (`Locked`).
;# A supplied password that fails decryption or key validation yields `Corrupt`.
;# Clear keys spend no attempts. Bcrypt units and AES blocks poll the caller's
;# cancellation and deadline. Use a callback that honors that same deadline.
;# CTR provides confidentiality. The key checks validate the decoded contents.
;# Keep the unlocked key in scope and register its exclusive context with
;# `ssh_credentials.backend`. Use `stdlib.ssh_private_key` as the adapter module,
;# `(adapter.Context r)` as its context type, and its `enumerate!`, `sign!`, and
;# `close!` hooks. The executable fixture in `stdlib/tests/ssh_private_key_api.tl`
;# shows the complete registration.
;# Call `(provider.open (private_key.context (&mut key)) limits)`, then use the
;# normal credential enumeration, signing and close operations. Closing the
;# provider retires the key and wipes the signer immediately. Failed registration
;# also retires the key. Use a `with` scope to release an unregistered key.
;# The caller owns the original armor and any copies held by the callback.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_aes256_ctr as ctr)
(import stdlib.crypto_bcrypt_pbkdf as bcrypt)
(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_operation_poll as operation)
(import stdlib.crypto_secret as secret)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_key_blob as blob)
(import stdlib.ssh_private_key_format as format)
(import stdlib.ssh_wire_core as wire)

;: The callback can supply a move-only passphrase or decline the request.
(defenum Passphrase
  (:cleanup close-passphrase)
  (Supplied secret.SecretBytes (:owned))
  (Declined)
  (PassphraseCanceled)
  (PassphraseUnavailable))

;: An allowance for callbacks across unlock calls, independent of work.
(defstruct Attempts
  (left i64 (:opaque)))

;: Allow at most this many passphrase requests. Zero or less disallows prompts.
(define (attempts [count : i64]) : Attempts
  (Attempts count))

;: Exclusive, cleanup-owned signing state and the canonical public identity.
(defstruct Key
  (:cleanup close-key)
  (signer ed.Ed25519Signer (:owned) (:opaque))
  (public buf.ByteBuf (:opaque))
  (active bool (:opaque)))

;: Either the validated key owner or one redacted credential failure.
(defenum UnlockResult
  (:cleanup close-unlock-result)
  (:must-use)
  (Unlocked Key (:owned))
  (Rejected credentials.Failure))

;: Use for callers that supply only unencrypted keys.
(define (no-passphrase) : Passphrase
  (Declined))

;: Translate parser failures to the provider's payload-free vocabulary.
(define (format-failure [error : format.KeyError]) : credentials.Failure
  (match error
    [(UnsupportedMode) Unsupported]
    [(UnsupportedKey) Unsupported]
    [(ResourcePolicy) ResourceLimit]
    [(PassphraseRequired) Locked]
    [(WrongPassphraseOrCorruptKey) Corrupt]
    [(Malformed) Corrupt]))

;: Copy an exact admitted range between live secret owners without exposing bytes.
(define (copy-fixed!
  [source : (& secret.SecretBytes)]
  [offset : i64]
  [destination : (&mut secret.SecretFixed)]
  [size : i64]) : bool
  (match (unsafe
    (secret.storage-copy-range!
      (& source.handle)
      0
      offset
      (& destination.handle)
      0
      size))
    [(SecretOk) true]
    [(SecretErr _) false]))

;: Consume the validated seed and require its mathematically derived public key
;: to agree with the copies already checked by the container parser.
(define (make-key [raw : format.RawKey] [inconsistent : credentials.Failure]) : UnlockResult
  (match raw
    [(Ed25519Key seed public)
      (let
        [fixed (secret.fixed-zero (secret.Secret32))]
        [copied (copy-fixed! (& seed) 0 (&mut fixed) 32)]
        (secret.close-bytes seed)
        (unless copied (secret.close-fixed fixed) (return (Rejected Corrupt)))
        (match (ed.signer-from-seed fixed)
          [(Ed25519SignerErr _) (Rejected inconsistent)]
          [(Ed25519SignerOk signer)
            (let
              [derived
                (ed.public-key-bytes (& (ed.signer-public-key (& signer))))]
              (unless
                (format.matches-public?
                  (__tl_bytes-view derived 0 32)
                  (& (wire.SshSpan 0 32))
                  (& public))
                (ed.close-signer signer)
                (return (Rejected inconsistent)))
              (match (blob.encode-ed25519
                (buf.as-bytes (& public))
                (& (wire.default-limits)))
                [(BlobError _)
                  (ed.close-signer signer)
                  (Rejected Corrupt)]
                [(Bytes encoded) (Unlocked (Key signer encoded true))]))]))]
    [_
      (format.close-key raw)
      (Rejected Unsupported)]))

;: Decrypt a known encrypted payload while its checked ciphertext pointer lives.
(define (decrypt
  [ciphertext : (& secret.SecretBytes)]
  [key : secret.SecretFixed]
  [counter : secret.SecretFixed]
  [control : (& (operation.Poll r))]) : ctr.CtrResult
  (let
    [length (secret.bytes-length ciphertext)]
    [witness : String ""]
    (match (unsafe
      (secret.bytes-read-pointer ciphertext 0 length))
      [(SecretReadErr error)
        (secret.close-fixed key)
        (secret.close-fixed counter)
        (ctr.CtrErr (ctr.CtrSecret error))]
      [(SecretReadOk data)
        (ctr.decrypt-controlled
          key
          counter
          (unsafe
            (buf.tl_bytes_view_from_str_parts data length (& witness)))
          length
          control)])))

;: Split the bcrypt output into AES key and counter and wipe intermediate storage.
(define (decrypt-derived
  [derived : bcrypt.BcryptPbkdfKey]
  [ciphertext : (& secret.SecretBytes)]
  [control : (& (operation.Poll r))]) : ctr.CtrResult
  (let
    [material
      (match (secret.bytes-new 48)
        [(SecretBytesOk owner) owner]
        [(SecretBytesErr error)
          (bcrypt.close-key derived)
          (return (ctr.CtrErr (ctr.CtrSecret error)))])]
    [copied (bcrypt.key-copy-range! (& derived) 0 (&mut material) 0 48)]
    (bcrypt.close-key derived)
    (match copied
      [(SecretErr error)
        (secret.close-bytes material)
        (ctr.CtrErr (ctr.CtrSecret error))]
      [(SecretOk)
        (let
          [key (secret.fixed-zero (secret.Secret32))]
          [counter (secret.fixed-zero (secret.Secret16))]
          [ok
            (and
              (copy-fixed! (& material) 0 (&mut key) 32)
              (copy-fixed! (& material) 32 (&mut counter) 16))]
          (secret.close-bytes material)
          (if ok
            (decrypt ciphertext key counter control)
            (begin
              (secret.close-fixed key)
              (secret.close-fixed counter)
              (ctr.CtrErr (ctr.CtrSecret (secret.SecretClosed))))))])))

;: The provider caps a passphrase at 1024 bytes, salt at 64 bytes and KDF at
;: 64 rounds (128 bcrypt-hash units for the 48-byte output).
(define (unlock-encrypted
  [input : (& e format.Envelope)]
  [ask : (-> Passphrase)]
  [control : (&mut (credentials.CallControl cancel-life))]
  [attempts : (&mut Attempts)]) : UnlockResult
  (let
    [h : (& e format.Header) (format.header input)]
    [ciphertext : (& e secret.SecretBytes) (format.payload input)]
    [policy (bcrypt.BcryptPbkdfPolicy 1024 64 64 48 128)]
    (when
      (or (> h.rounds policy.max-rounds) (> h.salt.len policy.max-salt-bytes))
      (return (Rejected ResourceLimit)))
    (when (<= attempts.left 0) (return (Rejected ResourceLimit)))
    (match (credentials.checkpoint!
      control
      (+
        (* h.rounds 2)
        (+ (secret.bytes-length ciphertext) policy.max-passphrase-bytes)))
      [(Failed why) (return (Rejected why))]
      [(Done) unit])
    (-= attempts.left 1)
    (let
      [response (ask)]
      (match (credentials.poll control)
        [(Failed why)
          (close-passphrase response)
          (return (Rejected why))]
        [(Done) unit])
      (let
        [passphrase
          (match response
            [(Declined) (return (Rejected Locked))]
            [(PassphraseCanceled) (return (Rejected Canceled))]
            [(PassphraseUnavailable) (return (Rejected Unavailable))]
            [(Supplied owner) owner])]
        (let
          [length (secret.bytes-length (& passphrase))]
          (when
            (or (= length 0) (> length policy.max-passphrase-bytes))
            (secret.close-bytes passphrase)
            (return
              (Rejected
                (if (= length 0)
                  Locked
                  ResourceLimit)))))
        (decrypt-and-validate input passphrase (& policy) control)))))

;: Consume the passphrase and use an immutable control borrow during crypto.
(define (decrypt-and-validate
  [input : (& e format.Envelope)]
  [passphrase : secret.SecretBytes]
  [policy : (& bcrypt.BcryptPbkdfPolicy)]
  [control : (& (credentials.CallControl cancel-life))]) : UnlockResult
  (let
    [h : (& e format.Header) (format.header input)]
    [ciphertext : (& e secret.SecretBytes) (format.payload input)]
    [operation (credentials.operation-control control)]
    [derived
      (bcrypt.derive-controlled
        (& passphrase)
        (buf.as-bytes (& h.salt))
        h.rounds
        48
        policy
        (& operation))]
    (secret.close-bytes passphrase)
    (match derived
      [(BcryptPbkdfErr (BcryptPbkdfCancelled _)) (Rejected Canceled)]
      [(BcryptPbkdfErr (BcryptPbkdfInterrupted why _))
        (Rejected (credentials.stop-failure why))]
      [(BcryptPbkdfErr _) (Rejected Corrupt)]
      [(BcryptPbkdfOk key)
        (match (credentials.poll control)
          [(Failed why)
            (bcrypt.close-key key)
            (return (Rejected why))]
          [(Done) unit])
        (match (decrypt-derived key ciphertext (& operation))
          [(CtrErr (CtrCancelled _)) (Rejected Canceled)]
          [(CtrErr (CtrInterrupted why _))
            (Rejected (credentials.stop-failure why))]
          [(CtrErr _) (Rejected Corrupt)]
          [(CtrPlaintextOk plain)
            (match (credentials.poll control)
              [(Failed why)
                (secret.close-bytes plain)
                (return (Rejected why))]
              [(Done) unit])
            (match (format.parse-decrypted input plain)
              [(ErrKey why) (Rejected (format-failure why))]
              [(OkKey raw) (make-key raw Corrupt)])])])))

;: Read one explicit key file. Charge armor bytes and one key validation unit
;: before parsing. A protected key charges ciphertext bytes, the passphrase
;: allowance and all bcrypt units before the single callback. No automatic retry.
(define (unlock
  [armor : (& bytes)]
  [limits : (& format.KeyLimits)]
  [ask : (-> Passphrase)]
  [control : (&mut (credentials.CallControl cancel-life))]
  [attempts : (&mut Attempts)]) : UnlockResult
  (match (credentials.checkpoint! control (buf.bytes-length armor))
    [(Failed why) (return (Rejected why))]
    [(Done) unit])
  (match (credentials.checkpoint! control 1)
    [(Failed why) (return (Rejected why))]
    [(Done) unit])
  (let
    [result
      (match (format.parse-envelope armor limits)
        [(ErrEnvelope why) (Rejected (format-failure why))]
        [(OkEnvelope envelope)
          (match (format.header (& envelope)).algorithm
            [(Rsa)
              (format.close-envelope envelope)
              (Rejected Unsupported)]
            [(Ed25519)
              (match (format.header (& envelope)).mode
                [(Clear)
                  (match (format.open-clear envelope)
                    [(ErrKey why) (Rejected (format-failure why))]
                    [(OkKey raw) (make-key raw Corrupt)])]
                [(Bcrypt)
                  (with
                    ([owned envelope format.close-envelope])
                    (unlock-encrypted (& owned) ask control attempts))])])])]
    (match (& result)
      [(Rejected (or (Canceled) (Deadline) (Unavailable))) (return result)]
      [_ unit])
    (match (credentials.poll control)
      [(Done) result]
      [(Failed why)
        (close-unlock-result result)
        (Rejected why)])))

;: Exclusive registration borrow. The provider close hook retires this key.
(defstruct Context
  (:lifetimes key-life)
  (key (&mut key-life Key) (:opaque)))

;: Borrow an unlocked key for exactly one live credential provider.
(define (context [key : (&mut key-life Key)]) : (Context key-life)
  (Context key))

;: Offer the one validated identity through the standard credential sink.
(define (enumerate!
  [context : (&mut (Context key-life))]
  [sink : (&mut (credentials.IdentitySink ctl cancel-life))]) : credentials.Status
  (unless context.key.active (return (Failed Stale)))
  (credentials.admit-identity!
    sink
    0
    (buf.as-bytes (& context.key.public))
    (One Ed25519)))

;: Sign the caller's exact preimage after reserving bounded signer work.
(define (sign!
  [context : (&mut (Context key-life))]
  [source : i64]
  [algorithm : credentials.SignatureAlgorithm]
  [preimage : (& bytes)]
  [sink : (&mut (credentials.SignSink ctl cancel-life))]) : credentials.Status
  (unless (and context.key.active (= source 0)) (return (Failed Stale)))
  (match algorithm
    [(Ed25519) unit]
    [_ (return (Failed Unsupported))])
  (match (credentials.signing-checkpoint!
    sink
    (+ 1 (buf.bytes-length preimage)))
    [(Failed why) (return (Failed why))]
    [(Done) unit])
  (match (ed.sign (&mut context.key.signer) preimage)
    [(Ed25519SignErr _) (Failed Corrupt)]
    [(Ed25519Signed signature)
      (credentials.admit-signature!
        sink
        Ed25519
        (__tl_bytes-view signature 0 64))]))

;: Retire the exclusive registration and wipe any signer it held.
(define (close! [context : (&mut (Context key-life))]) : credentials.Status
  (when
    context.key.active
    (set! context.key.active false)
    (ed.retire-signer! (&mut context.key.signer)))
  Done)

(cfg
  test
  (define (signer-retired? [key : (& Key)]) : bool
    (ed.signer-retired? (& key.signer))))