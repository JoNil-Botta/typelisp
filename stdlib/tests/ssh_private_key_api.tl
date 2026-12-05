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
(include-str rsa "stdlib/tests/fixtures/openssh-private-key/rsa.txt")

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
    (set! prompts 0)
    (match (private_key.unlock
      (buf.str-as-bytes armor)
      (& (format.default-limits))
      correct
      (&mut control))
      [(Rejected _) (io.panic "fixture unlock failed")]
      [(Unlocked key)
        (with
          ([owned key private_key.close-key])
          (exercise (&mut owned) (&mut control)))])
    (test.assert-i64-eq
      prompts
      expected-prompts
      "one callback only for encrypted armor")
    (when (= expected-prompts 1) (assert-passphrase-wiped))))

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
    (set! prompts 0)
    (match (private_key.unlock
      (buf.str-as-bytes armor)
      (& (format.default-limits))
      callback
      (&mut control))
      [(Unlocked key)
        (private_key.close-key key)
        (io.panic "invalid fixture published a signer")]
      [(Rejected actual)
        (let
          [actual-label (credentials.failure-label actual)]
          [expected-label (credentials.failure-label why)]
          (test.assert-true
            (credentials.same-preimage?
              (buf.str-as-bytes (& actual-label))
              (buf.str-as-bytes (& expected-label)))
            "redacted failure category"))])
    (test.assert-i64-eq
      prompts
      expected-prompts
      "callback bounded by preflight")
    (when (= expected-prompts 1) (assert-passphrase-wiped))))

(define (main) : i64
  (let
    [deadline : i64 9223372036854775807]
    (success (& clear) 0)
    (success (& encrypted) 1)
    (reject (& encrypted) incorrect Locked 4096 deadline 1)
    (reject (& encrypted) private_key.no-passphrase Locked 4096 deadline 0)
    (reject (& bad-checkints) correct Locked 4096 deadline 1)
    (reject (& bad-padding) correct Locked 4096 deadline 1)
    (reject (& bad-encrypted-seed) correct Locked 4096 deadline 1)
    (reject (& bad-seed) correct Corrupt 4096 deadline 0)
    (reject (& bad-public) correct Corrupt 4096 deadline 0)
    (reject (& bad-cipher) correct Unsupported 4096 deadline 0)
    (reject (& rsa) correct Unsupported 4096 deadline 0)
    (reject (& bad-rounds) correct ResourceLimit 4096 deadline 0)
    (reject (& encrypted) correct ResourceLimit 1000 deadline 0)
    (reject (& encrypted) correct Deadline 4096 -1 0)
    42))