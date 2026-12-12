;# Exercise OpenSSH RSA keys through the RSA credential provider hooks.
;# Fixtures come from the recipe in the fixtures README; the signatures are independent
;# OpenSSL RSASSA-PKCS1-v1_5 outputs over the five bytes 2a 00 ff 00 0a.
(import stdlib.base64 as b64)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_rsa_core as rsa-core)
(import stdlib.crypto_rsa_verify as rsa-verify)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_private_key_format as format)
(import stdlib.test)
(import (credentials.backend
  stdlib.ssh_private_key
  (adapter.RsaContext r)
  adapter.rsa-enumerate!
  adapter.rsa-sign!
  adapter.rsa-close!
  c212_ssh_private_key_rsa.provider) as provider)

(include-str clear "stdlib/tests/fixtures/openssh-private-key/rsa2048-clear.txt")
(include-str encrypted "stdlib/tests/fixtures/openssh-private-key/rsa2048-encrypted.txt")
(include-str expected-blob "stdlib/tests/fixtures/openssh-private-key/rsa2048-public.txt")
(include-str expected-sha256 "stdlib/tests/fixtures/openssh-private-key/rsa2048-sha256.txt")
(include-str expected-sha512 "stdlib/tests/fixtures/openssh-private-key/rsa2048-sha512.txt")
(include-str small "stdlib/tests/fixtures/openssh-private-key/rsa.txt")

(define prompts : i64
  0)
(define last-passphrase : secret.SecretHandle
  (unsafe
    (secret.SecretHandle (ptr-null : (MutPtr secret.SecretStorage)) 0)))
(define work : i64
  1000000)
(define forever : i64
  9223372036854775807)

(define (supply [text : String]) : private_key.Passphrase
  (+= prompts 1)
  (match (secret.bytes-from-bytes
    (buf.str-as-bytes (& text))
    (buf.bytes-length (buf.str-as-bytes (& text))))
    [(SecretBytesOk passphrase)
      (set! last-passphrase passphrase.handle)
      (Supplied passphrase)]
    [(SecretBytesErr _) (io.panic "fixture allocation failed")]))

(define (correct) : private_key.Passphrase
  (supply "fixture"))

(define (incorrect) : private_key.Passphrase
  (supply "fixturf"))

(define (assert-passphrase-wiped) : unit
  (test.assert-false
    (unsafe
      (secret.storage-live? last-passphrase.storage last-passphrase.generation))
    "callback passphrase consumed and wiped"))

(define (decode-fixture [text : (& str)] [chars : i64] [max : i64]) : buf.ByteBuf
  (match (b64.decode (buf.bytes-slice-view (buf.str-as-bytes text) 0 chars) max)
    [(Base64DecodeOk data) data]
    [_ (io.panic "invalid base64 fixture")]))

(define message : (Array u8 5)
  (array
    (cast 42 : u8)
    (cast 0 : u8)
    (cast 255 : u8)
    (cast 0 : u8)
    (cast 10 : u8)))

;: Sign with one RSA-SHA2 algorithm and compare against the OpenSSL bytes.
(define (sign-and-check
  [live : (&mut (provider.Provider r))]
  [token : credentials.IdentityToken]
  [algorithm : credentials.SignatureAlgorithm]
  [sha512 : bool]
  [control : (&mut (credentials.CallControl cancel-life))]) : unit
  (let
    [expected
      (if sha512
        (decode-fixture (& expected-sha512) 344 256)
        (decode-fixture (& expected-sha256) 344 256))]
    (match (provider.sign!
      live
      token
      algorithm
      (__tl_bytes-view message 0 5)
      control)
      [(SignFailed _) (io.panic "RSA signing failed")]
      [(Signed signature)
        (with
          ([owned signature credentials.wipe-signature])
          (let
            [raw (credentials.signature-bytes (& owned))]
            (test.assert-i64-eq
              (buf.bytes-length raw)
              256
              "modulus-width signature")
            (test.assert-true
              (credentials.same-preimage? raw (buf.as-bytes (& expected)))
              "signature matches the independent OpenSSL vector")
            (match (provider.identity-view live)
              [(slice identity)
                (match (identity-rsa-key identity)
                  [(ErrRsaPublicKey _) (io.panic "identity blob is not RSA")]
                  [(OkRsaPublicKey key)
                    (test.assert-true
                      (match (if sha512
                        (rsa-verify.verify-pkcs1
                          (& (rsa-verify.RsaSha512))
                          (& key)
                          (__tl_bytes-view message 0 5)
                          raw)
                        (rsa-verify.verify-pkcs1
                          (& (rsa-verify.RsaSha256))
                          (& key)
                          (__tl_bytes-view message 0 5)
                          raw))
                        [(RsaVerifyOk) true]
                        [_ false])
                      "signature verifies under the published identity")
                    (test.assert-false
                      (match (rsa-verify.verify-pkcs1
                        (& (rsa-verify.RsaSha256))
                        (& key)
                        (__tl_bytes-view message 0 4)
                        raw)
                        [(RsaVerifyOk) true]
                        [_ false])
                      "a different preimage does not verify")])]
              [_ (io.panic "expected one identity")])))])))

;: Parse the RSA public key of a published ssh-rsa identity blob: string name
;: (4+7), mpint e (4+3), mpint n (4+257 with its sign octet).
(define (identity-rsa-key [identity : (& credentials.Identity)]) : rsa-core.ResultRsaPublicKey
  (rsa-core.parse-public-key
    (buf.bytes-slice-view (credentials.identity-public-blob identity) 23 256)
    (buf.bytes-slice-view (credentials.identity-public-blob identity) 15 3)))

(define (exercise
  [key : (&mut key-life private_key.RsaKey)]
  [control : (&mut (credentials.CallControl cancel-life))]) : unit
  (match (provider.open
    (private_key.rsa-context key)
    (credentials.default-limits))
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
              [(slice identity)
                (let
                  [expected (decode-fixture (& expected-blob) 372 279)]
                  (test.assert-true
                    (credentials.same-preimage?
                      (credentials.identity-public-blob identity)
                      (buf.as-bytes (& expected)))
                    "frozen ssh-keygen public blob")
                  (test.assert-true
                    (match (credentials.identity-algorithms identity)
                      [(Two (RsaSha512) (RsaSha256)) true]
                      [_ false])
                    "rsa-sha2-512 then rsa-sha2-256, never ssh-rsa")
                  (credentials.identity-token identity))]
              [_ (io.panic "expected one identity")])]
          (sign-and-check (&mut live) token RsaSha512 true control)
          (sign-and-check (&mut live) token RsaSha256 false control)
          (test.assert-true
            (match (provider.sign!
              (&mut live)
              token
              Ed25519
              (__tl_bytes-view message 0 5)
              control)
              [(SignFailed _) true]
              [(Signed unexpected)
                (credentials.wipe-signature unexpected)
                false])
            "an RSA key never signs another algorithm")
          (test.assert-true
            (match (provider.close! (&mut live))
              [(Done) true]
              [_ false])
            "credential close")
          (test.assert-true
            (match (provider.sign!
              (&mut live)
              token
              RsaSha512
              (__tl_bytes-view message 0 5)
              control)
              [(SignFailed (Stale)) true]
              [(SignFailed _) false]
              [(Signed unexpected)
                (credentials.wipe-signature unexpected)
                false])
            "closed provider rejects previous identity")))]))

(define (assert-stale
  [key : (&mut key-life private_key.RsaKey)]
  [control : (&mut (credentials.CallControl cancel-life))]) : unit
  (match (provider.open
    (private_key.rsa-context key)
    (credentials.default-limits))
    [(OpenFailed _) (io.panic "registration rejected retired context")]
    [(Opened opened)
      (with
        ([live opened provider.release-provider])
        (match (provider.enumerate! (&mut live) control)
          [(Failed (Stale)) unit]
          [_ (io.panic "retired key offered an identity")]))]))

(define (success [armor : (& str)] [expected-prompts : i64]) : unit
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) forever work)]
    [attempts (private_key.attempts expected-prompts)]
    (set! prompts 0)
    (match (private_key.unlock
      (buf.str-as-bytes armor)
      (& (format.default-limits))
      correct
      (&mut control)
      (&mut attempts))
      [(Rejected _) (io.panic "RSA fixture unlock failed")]
      [(Unlocked other)
        (private_key.close-key other)
        (io.panic "RSA fixture unlocked as Ed25519")]
      [(UnlockedRsa key)
        (with
          ([owned key private_key.close-rsa-key])
          (cfg
            test
            (test.assert-false
              (private_key.rsa-signer-retired? (& owned))
              "live signer")
            unit)
          (exercise (&mut owned) (&mut control))
          (cfg
            test
            (test.assert-true
              (private_key.rsa-signer-retired? (& owned))
              "close retired owned signer")
            unit)
          (assert-stale (&mut owned) (&mut control)))])
    (test.assert-i64-eq
      prompts
      expected-prompts
      "one callback only for encrypted armor")
    (when (= expected-prompts 1) (assert-passphrase-wiped))))

;: A cancellation visible before the private operation releases nothing.
(define (canceled-signing) : unit
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) forever work)]
    [attempts (private_key.attempts 0)]
    (match (private_key.unlock
      (buf.str-as-bytes (& clear))
      (& (format.default-limits))
      correct
      (&mut control)
      (&mut attempts))
      [(Rejected _) (io.panic "RSA fixture unlock failed")]
      [(Unlocked other)
        (private_key.close-key other)
        (io.panic "RSA fixture unlocked as Ed25519")]
      [(UnlockedRsa key)
        (with
          ([owned key private_key.close-rsa-key])
          (match (provider.open
            (private_key.rsa-context (&mut owned))
            (credentials.default-limits))
            [(OpenFailed _) (io.panic "provider registration failed")]
            [(Opened opened)
              (with
                ([live opened provider.release-provider])
                (match (provider.enumerate! (&mut live) (&mut control))
                  [(Done) unit]
                  [_ (io.panic "enumerate failed")])
                (let
                  [token
                    (match (provider.identity-view (& live))
                      [(slice identity) (credentials.identity-token identity)]
                      [_ (io.panic "expected one identity")])]
                  (credentials.cancel! (& cancel))
                  (test.assert-true
                    (match (provider.sign!
                      (&mut live)
                      token
                      RsaSha256
                      (__tl_bytes-view message 0 5)
                      (&mut control))
                      [(SignFailed (Canceled)) true]
                      [(SignFailed _) false]
                      [(Signed unexpected)
                        (credentials.wipe-signature unexpected)
                        false])
                    "canceled signing releases no signature")))]))])))

(define (expect-rejection
  [armor : (& bytes)]
  [callback : (-> private_key.Passphrase)]
  [why : credentials.Failure]
  [expected-prompts : i64]
  [label : String]) : unit
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) forever work)]
    [attempts (private_key.attempts 1)]
    (set! prompts 0)
    (match (private_key.unlock
      armor
      (& (format.default-limits))
      callback
      (&mut control)
      (&mut attempts))
      [(Unlocked key)
        (private_key.close-key key)
        (io.panic "invalid fixture published a signer")]
      [(UnlockedRsa key)
        (private_key.close-rsa-key key)
        (io.panic label)]
      [(Rejected actual)
        (let
          [actual-label (credentials.failure-label actual)]
          [expected-label (credentials.failure-label why)]
          (test.assert-true
            (credentials.same-preimage?
              (buf.str-as-bytes (& actual-label))
              (buf.str-as-bytes (& expected-label)))
            label))])
    (test.assert-i64-eq prompts expected-prompts "callback count")
    (when (= expected-prompts 1) (assert-passphrase-wiped))))

;: Decode the base64 body between the fixed armor lines.
(define (decode-armor [v : (& bytes)]) : buf.ByteBuf
  (let
    [body (buf.new)]
    [stop (- (buf.bytes-length v) 34)]
    (for [i (iterator.range 36 stop)]
      (let
        [c (buf.bytes-ref v i)]
        (unless (= c (cast 10 : u8)) (set! body (buf.push body c)))))
    (match (b64.decode (buf.as-bytes (& body)) 65536)
      [(Base64DecodeOk data) data]
      [_ (io.panic "invalid armor fixture")])))

;: Re-armor decoded container bytes with 70-column lines.
(define (encode-armor [decoded : (& bytes)]) : buf.ByteBuf
  (let
    [text
      (match (b64.encode decoded 65536)
        [(Base64EncodeOk data) data]
        [_ (io.panic "encode failed")])]
    [out (buf.append-string (buf.new) "-----BEGIN OPENSSH PRIVATE KEY-----\n")]
    [n (buf.bytes-length (buf.as-bytes (& text)))]
    [at : i64 0]
    (while (< at n)
      (let
        [count
          (if (< (- n at) 70)
            (- n at)
            70)]
        (set! out (buf.append-bytes-range out (buf.as-bytes (& text)) at count))
        (set! out (buf.push out (cast 10 : u8)))
        (+= at count)))
    (buf.append-string out "-----END OPENSSH PRIVATE KEY-----\n")))

;: Big-endian u32 at an offset of the decoded container.
(define (u32-at [v : (& bytes)] [at : i64]) : i64
  (let
    [value : i64 0]
    (for [i (iterator.range 0 4)]
      (set!
        value
        (bit-or (shl value 8) (cast (buf.bytes-ref v (+ at i)) : i64))))
    value))

;: Offset just past one SSH string.
(define (skip-string [v : (& bytes)] [at : i64]) : i64
  (+ at (+ 4 (u32-at v at))))

;: Offset of the private list's length field.
(define (private-list [v : (& bytes)]) : i64
  (let
    [at : i64 15]
    (set! at (skip-string v at))
    (set! at (skip-string v at))
    (set! at (skip-string v at))
    (set! at (+ at 4))
    (skip-string v at)))

;: Offset of RSA private field `index` (0 n, 1 e, 2 d, 3 iqmp, 4 p, 5 q).
(define (rsa-field [v : (& bytes)] [index : i64]) : i64
  (let
    [at : i64 (+ (private-list v) 12)]
    (set! at (skip-string v at))
    (for [_ (iterator.range 0 index)]
      (set! at (skip-string v at)))
    at))

;: Flip the low bit of the last magnitude byte of one RSA field.
(define (tamper-field [index : i64] [label : String]) : unit
  (let
    [decoded (decode-armor (buf.str-as-bytes (& clear)))]
    [at (rsa-field (buf.as-bytes (& decoded)) index)]
    [last (+ at (+ 3 (u32-at (buf.as-bytes (& decoded)) at)))]
    [old (buf.bytes-ref (buf.as-bytes (& decoded)) last)]
    (buf.bytes-set!
      (buf.as-mut-bytes (&mut decoded))
      last
      (bit-xor old (cast 1 : u8)))
    (let
      [armor (encode-armor (buf.as-bytes (& decoded)))]
      (expect-rejection (buf.as-bytes (& armor)) correct Corrupt 0 label))))

;: Swap equal-length p and q; iqmp no longer inverts the supplied order.
(define (swap-factors) : unit
  (let
    [decoded (decode-armor (buf.str-as-bytes (& clear)))]
    [p (rsa-field (buf.as-bytes (& decoded)) 4)]
    [q (rsa-field (buf.as-bytes (& decoded)) 5)]
    [size (+ 4 (u32-at (buf.as-bytes (& decoded)) p))]
    (test.assert-i64-eq
      size
      (+ 4 (u32-at (buf.as-bytes (& decoded)) q))
      "fixture factors have equal encoded length")
    (for [i (iterator.range 0 size)]
      (let
        [a (buf.bytes-ref (buf.as-bytes (& decoded)) (+ p i))]
        [b (buf.bytes-ref (buf.as-bytes (& decoded)) (+ q i))]
        (buf.bytes-set! (buf.as-mut-bytes (&mut decoded)) (+ p i) b)
        (buf.bytes-set! (buf.as-mut-bytes (&mut decoded)) (+ q i) a)))
    (let
      [armor (encode-armor (buf.as-bytes (& decoded)))]
      (expect-rejection
        (buf.as-bytes (& armor))
        correct
        Corrupt
        0
        "swapped factors rejected"))))

;: Flip one ciphertext bit inside the encrypted private exponent. CTR is
;: malleable, so only key validation can catch it.
(define (tamper-ciphertext) : unit
  (let
    [decoded (decode-armor (buf.str-as-bytes (& encrypted)))]
    [at (+ (private-list (buf.as-bytes (& decoded))) 400)]
    [old (buf.bytes-ref (buf.as-bytes (& decoded)) at)]
    (buf.bytes-set!
      (buf.as-mut-bytes (&mut decoded))
      at
      (bit-xor old (cast 16 : u8)))
    (let
      [armor (encode-armor (buf.as-bytes (& decoded)))]
      (expect-rejection
        (buf.as-bytes (& armor))
        correct
        Corrupt
        1
        "ciphertext mutation collapses to corrupt"))))

(define (main) : i64
  (success (& clear) 0)
  (success (& encrypted) 1)
  (canceled-signing)
  (expect-rejection
    (buf.str-as-bytes (& encrypted))
    incorrect
    Corrupt
    1
    "wrong passphrase collapses to corrupt")
  (expect-rejection
    (buf.str-as-bytes (& encrypted))
    private_key.no-passphrase
    Locked
    0
    "declined passphrase")
  (expect-rejection
    (buf.str-as-bytes (& small))
    correct
    Unsupported
    0
    "1024-bit modulus rejected before any prompt")
  (tamper-field 0 "inner modulus mismatch")
  (tamper-field 1 "inner exponent mismatch")
  (tamper-field 2 "private exponent mutation")
  (tamper-field 3 "CRT coefficient mutation")
  (tamper-field 4 "factor p mutation")
  (tamper-field 5 "factor q mutation")
  (swap-factors)
  (tamper-ciphertext)
  (let
    [decoded (decode-armor (buf.str-as-bytes (& clear)))]
    [roundtrip (encode-armor (buf.as-bytes (& decoded)))]
    (test.assert-true
      (credentials.same-preimage?
        (buf.as-bytes (& roundtrip))
        (buf.str-as-bytes (& clear)))
      "armor helpers reproduce the fixture exactly"))
  42)