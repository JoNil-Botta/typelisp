;# Exercise the OpenSSH key provider through the public credential driver.
(import stdlib.base64 as b64)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_private_key_format as format)
(import stdlib.test)
(import (credentials.backend
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  ssh_private_key_api.provider) as provider)

(include-str encrypted "stdlib/tests/fixtures/openssh-private-key/encrypted.txt")
(include-str clear "stdlib/tests/fixtures/openssh-private-key/clear.txt")
(include-str expected-blob "stdlib/tests/fixtures/openssh-private-key/public.txt")
(include-str bad-checkints "stdlib/tests/fixtures/openssh-private-key/checkints.txt")
(include-str bad-padding "stdlib/tests/fixtures/openssh-private-key/padding.txt")
(include-str bad-cipher "stdlib/tests/fixtures/openssh-private-key/unsupported.txt")
(include-str bad-rounds "stdlib/tests/fixtures/openssh-private-key/rounds.txt")
(include-str bad-encrypted-seed "stdlib/tests/fixtures/openssh-private-key/encrypted-seed-mismatch.txt")
(include-str bad-seed "stdlib/tests/fixtures/openssh-private-key/seed-mismatch.txt")
(include-str bad-public "stdlib/tests/fixtures/openssh-private-key/public-mismatch.txt")
(include-str rsa1024 "stdlib/tests/fixtures/openssh-private-key/rsa.txt")

(define prompts : i64
  0)
(define last-passphrase : secret.SecretHandle
  (unsafe
    (secret.SecretHandle (ptr-null : (MutPtr secret.SecretStorage)) 0)))

(define (supply [text : String]) : private_key.Passphrase
  (+= prompts 1)
  (match (secret.bytes-from-bytes (buf.str-as-bytes (& text)) 7)
    [(SecretBytesOk passphrase)
      (set! last-passphrase passphrase.handle)
      (Supplied passphrase)]
    [(SecretBytesErr _) (io.panic "fixture allocation failed")]))

(define (correct) : private_key.Passphrase
  (supply "fixture"))

(define (incorrect) : private_key.Passphrase
  (supply "wrong"))

(define (empty) : private_key.Passphrase
  (match (secret.bytes-new 0)
    [(SecretBytesOk passphrase)
      (+= prompts 1)
      (Supplied passphrase)]
    [(SecretBytesErr _) (io.panic "fixture allocation failed")]))

(define (decline) : private_key.Passphrase
  (+= prompts 1)
  (Declined))

(define (assert-passphrase-wiped) : unit
  (test.assert-false
    (unsafe
      (secret.storage-live? last-passphrase.storage last-passphrase.generation))
    "callback ownership consumed")
  (let
    [data
      (unsafe
        (secret.storage-data last-passphrase.storage))]
    [index : i64 0]
    [difference : u8 (cast 0 : u8)]
    (while (< index 7)
      (set!
        difference
        (bit-or
          difference
          (unsafe
            (ptr-read (ptr-offset data index)))))
      (+= index 1))
    (test.assert-true (= difference (cast 0 : u8)) "passphrase capacity wiped")))

(define (verify-signature
  [identity : (& ident credentials.Identity)]
  [preimage : (& bytes)]
  [signature : (& sig credentials.Signature)]) : unit
  (let
    [public : (& ident bytes) (credentials.identity-public-blob identity)]
    [expected
      (match (b64.decode
        (buf.bytes-slice-view (buf.str-as-bytes (& expected-blob)) 0 68)
        51)
        [(Base64DecodeOk data) data]
        [_ (io.panic "invalid public fixture")])]
    (test.assert-true
      (credentials.same-preimage? public (buf.as-bytes (& expected)))
      "frozen ssh-keygen public blob")
    (match (ed.public-key-parse (buf.bytes-slice-view public 19 32))
      [(Ed25519KeyErr _) (io.panic "invalid identity public key")]
      [(Ed25519KeyOk key)
        (let
          [raw : (& sig bytes) (credentials.signature-bytes signature)]
          (test.assert-true
            (match (ed.verify key preimage raw)
              [(Ed25519Valid) true]
              [_ false])
            "signature over exact preimage")
          (test.assert-false
            (match (ed.verify key (buf.bytes-slice-view preimage 0 2) raw)
              [(Ed25519Valid) true]
              [_ false])
            "truncating the preimage invalidates the signature"))])))

(define (exercise
  [key : (&mut key-life private_key.Key)]
  [control : (&mut (credentials.CallControl cancel-life))]) : unit
  (match (provider.open (private_key.context key) (credentials.default-limits))
    [(OpenFailed _) (io.panic "provider registration failed")]
    [(Opened opened)
      (with
        ([live opened provider.release-provider])
        (test.assert-true
          (match (provider.enumerate! (&mut live) control)
            [(Done) true]
            [_ false])
          "enumerate one identity")
        (let
          [token
            (match (provider.identity-view (& live))
              [(slice identity) (credentials.identity-token identity)]
              [_ (io.panic "expected one identity")])]
          [message : (Array u8 5)
            (array
              (cast 42 : u8)
              (cast 0 : u8)
              (cast 255 : u8)
              (cast 0 : u8)
              (cast 10 : u8))]
          (match (provider.sign!
            (&mut live)
            token
            Ed25519
            (__tl_bytes-view message 0 5)
            control)
            [(SignFailed _) (io.panic "signing failed")]
            [(Signed signature)
              (with
                ([owned signature credentials.wipe-signature])
                (match (provider.identity-view (& live))
                  [(slice identity)
                    (verify-signature
                      identity
                      (__tl_bytes-view message 0 5)
                      (& owned))]
                  [_ (io.panic "expected retained identity")]))])
          (test.assert-true
            (match (provider.close! (&mut live))
              [(Done) true]
              [_ false])
            "credential close")
          (test.assert-true
            (match (provider.sign!
              (&mut live)
              token
              Ed25519
              (__tl_bytes-view message 0 5)
              control)
              [(SignFailed (Stale)) true]
              [(SignFailed _) false]
              [(Signed unexpected)
                (credentials.wipe-signature unexpected)
                false])
            "closed provider rejects previous identity")))]))

(define (success [armor : (& str)] [expected-prompts : i64]) : unit
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 4096)]
    [attempts (private_key.attempts expected-prompts)]
    (set! prompts 0)
    (match (private_key.unlock
      (buf.str-as-bytes armor)
      (& (format.default-limits))
      correct
      (&mut control)
      (&mut attempts))
      [(Rejected _) (io.panic "fixture unlock failed")]
      [(UnlockedRsa other)
        (private_key.close-rsa-key other)
        (io.panic "Ed25519 fixture unlocked as RSA")]
      [(Unlocked key)
        (with
          ([owned key private_key.close-key])
          (cfg
            test
            (test.assert-false
              (private_key.signer-retired? (& owned))
              "live signer")
            unit)
          (exercise (&mut owned) (&mut control))
          (cfg
            test
            (test.assert-true
              (private_key.signer-retired? (& owned))
              "close retired owned signer")
            unit)
          (assert-stale (&mut owned) (&mut control)))])
    (test.assert-i64-eq
      prompts
      expected-prompts
      "one callback only for encrypted armor")
    (when (= expected-prompts 1) (assert-passphrase-wiped))))

(define (assert-stale
  [key : (&mut key-life private_key.Key)]
  [control : (&mut (credentials.CallControl cancel-life))]) : unit
  (match (provider.open (private_key.context key) (credentials.default-limits))
    [(OpenFailed _) (io.panic "registration rejected retired context")]
    [(Opened opened)
      (with
        ([live opened provider.release-provider])
        (match (provider.enumerate! (&mut live) control)
          [(Failed (Stale)) unit]
          [_ (io.panic "retired key offered an identity")]))]))

(define (failed-registration) : unit
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 4096)]
    [attempts (private_key.attempts 0)]
    [limits (credentials.default-limits)]
    (set! limits.identities -1)
    (match (private_key.unlock
      (buf.str-as-bytes (& clear))
      (& (format.default-limits))
      correct
      (&mut control)
      (&mut attempts))
      [(Rejected _) (io.panic "fixture unlock failed")]
      [(UnlockedRsa other)
        (private_key.close-rsa-key other)
        (io.panic "Ed25519 fixture unlocked as RSA")]
      [(Unlocked key)
        (with
          ([owned key private_key.close-key])
          (match (provider.open (private_key.context (&mut owned)) limits)
            [(OpenFailed (ResourceLimit)) unit]
            [(OpenFailed _) (io.panic "unexpected registration failure")]
            [(Opened unexpected)
              (provider.release-provider unexpected)
              (io.panic "invalid limits admitted")])
          (cfg
            test
            (test.assert-true
              (private_key.signer-retired? (& owned))
              "failed open retired owned signer")
            unit)
          (assert-stale (&mut owned) (&mut control)))])))

(define (reject-with-control
  [armor : (& str)]
  [callback : (-> private_key.Passphrase)]
  [why : credentials.Failure]
  [control : (&mut (credentials.CallControl cancel-life))]
  [attempts : (&mut private_key.Attempts)]) : unit
  (match (private_key.unlock
    (buf.str-as-bytes armor)
    (& (format.default-limits))
    callback
    control
    attempts)
    [(Unlocked key)
      (private_key.close-key key)
      (io.panic "invalid fixture published a signer")]
    [(UnlockedRsa key)
      (private_key.close-rsa-key key)
      (io.panic "invalid fixture published an RSA signer")]
    [(Rejected actual)
      (let
        [actual-label (credentials.failure-label actual)]
        [expected-label (credentials.failure-label why)]
        (test.assert-true
          (credentials.same-preimage?
            (buf.str-as-bytes (& actual-label))
            (buf.str-as-bytes (& expected-label)))
          "redacted failure category"))]))

(define (reject
  [armor : (& str)]
  [callback : (-> private_key.Passphrase)]
  [why : credentials.Failure]
  [work : i64]
  [deadline : i64]
  [expected-prompts : i64]) : unit
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) deadline work)]
    [attempts (private_key.attempts 1)]
    (set! prompts 0)
    (reject-with-control armor callback why (&mut control) (&mut attempts))
    (test.assert-i64-eq
      prompts
      expected-prompts
      "callback bounded by preflight")
    (when (= expected-prompts 1) (assert-passphrase-wiped))))

(define (repeated-unlock) : unit
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 32768)]
    [attempts (private_key.attempts 3)]
    (set! prompts 0)
    (reject-with-control
      (& encrypted)
      decline
      Locked
      (&mut control)
      (&mut attempts))
    (reject-with-control
      (& encrypted)
      empty
      Locked
      (&mut control)
      (&mut attempts))
    (reject-with-control
      (& encrypted)
      incorrect
      Corrupt
      (&mut control)
      (&mut attempts))
    (assert-passphrase-wiped)
    (reject-with-control
      (& encrypted)
      correct
      ResourceLimit
      (&mut control)
      (&mut attempts))
    (test.assert-i64-eq
      prompts
      3
      "aggregate attempts exhausted with work remaining")
    (credentials.cancel! (& cancel))
    (reject-with-control
      (& encrypted)
      correct
      Canceled
      (&mut control)
      (&mut attempts))))

(define (main) : i64
  (let
    [deadline : i64 9223372036854775807]
    (success (& clear) 0)
    (success (& encrypted) 1)
    (failed-registration)
    (repeated-unlock)
    (reject (& encrypted) incorrect Corrupt 4096 deadline 1)
    (reject (& encrypted) private_key.no-passphrase Locked 4096 deadline 0)
    (reject (& bad-checkints) correct Corrupt 4096 deadline 1)
    (reject (& bad-padding) correct Corrupt 4096 deadline 1)
    (reject (& bad-encrypted-seed) correct Corrupt 4096 deadline 1)
    (reject (& bad-seed) correct Corrupt 4096 deadline 0)
    (reject (& bad-public) correct Corrupt 4096 deadline 0)
    (reject (& bad-cipher) correct Unsupported 4096 deadline 0)
    (reject (& rsa1024) correct Unsupported 4096 deadline 0)
    (reject (& bad-rounds) correct ResourceLimit 4096 deadline 0)
    (reject (& encrypted) correct ResourceLimit 1000 deadline 0)
    (reject (& encrypted) correct Deadline 4096 -1 0)
    42))

(test
  ssh-private-key-retires-signer-before-key-close
  (success (& clear) 0)
  (failed-registration))