(import stdlib.crypto_p256_ecdh as ecdh)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.test)

(define (require-pair [result : ecdh.KeyGenResult]) : ecdh.KeyPair
  (match result
    [(KeyGenOk pair) pair]
    [(KeyGenErr _) (io.panic "P-256 key generation failed")]))

(define (require-agreement!
  [key : (& ecdh.KeyPair)]
  [peer : (& bytes)]
  [sink : (&mut secret.SecretFixed)]) : unit
  (match (ecdh.agree! key peer sink)
    [(DeriveOk) unit]
    [(DeriveErr _) (io.panic "P-256 agreement failed")]))

(define (equal-secrets
  [a : (& secret.SecretFixed)]
  [b : (& secret.SecretFixed)]) : unit
  (match (secret.fixed-equal a b)
    [(SecretCompareOk equal) (test.assert-true equal "exact shared x")]
    [(SecretCompareErr _) (io.panic "P-256 equality failed")]))

(define (check-public [key : (& pair ecdh.KeyPair)]) : unit
  (let
    [share : (& pair bytes) (ecdh.public-share key)]
    (test.assert-i64-eq (buf.bytes-length share) 65 "SEC1 length")
    (test.assert-i64-eq (cast (buf.bytes-ref share 0) : i64) 4 "SEC1 prefix")))

(define (reject-peer!
  [key : (& ecdh.KeyPair)]
  [peer : (& bytes)]
  [sink : (&mut secret.SecretFixed)]
  [reference : (& secret.SecretFixed)]) : unit
  (match (ecdh.agree! key peer sink)
    [(DeriveErr (InvalidPoint _)) (equal-secrets sink reference)]
    [_ (io.panic "malformed SEC1 peer accepted")]))

;; Two calls through the production OS adapter, with no statistical assertion.
;; Compare both directions, then verify peer errors preserve a nonempty sink.
(define (main) : i64
  (with
    ([alice (require-pair (ecdh.generate)) ecdh.close-key-pair]
      [bob (require-pair (ecdh.generate)) ecdh.close-key-pair]
      [first (secret.fixed-zero (secret.Secret32)) secret.close-fixed]
      [second (secret.fixed-zero (secret.Secret32)) secret.close-fixed]
      [oversized (secret.fixed-zero (secret.Secret48)) secret.close-fixed])
    (check-public (& alice))
    (check-public (& bob))
    (require-agreement! (& alice) (ecdh.public-share (& bob)) (&mut first))
    (require-agreement! (& bob) (ecdh.public-share (& alice)) (&mut second))
    (equal-secrets (& first) (& second))
    (match (ecdh.agree! (& alice) (ecdh.public-share (& bob)) (&mut oversized))
      [(DeriveErr (StorageError (SecretLengthMismatch 32 48))) unit]
      [_ (io.panic "oversized ECDH sink accepted")])
    (let
      [valid : (& bob bytes) (ecdh.public-share (& bob))]
      [malformed (buf.with-capacity 66)]
      [infinity (buf.push (buf.new) (cast 0 : u8))]
      (reject-peer!
        (& alice)
        (buf.as-bytes (& infinity))
        (&mut first)
        (& second))
      (reject-peer!
        (& alice)
        (buf.bytes-slice-view valid 0 64)
        (&mut first)
        (& second))
      (for [i (iterator.range 0 65)]
        (set! malformed (buf.push malformed (buf.bytes-ref valid i))))
      (set! malformed (buf.push malformed (cast 0 : u8)))
      (reject-peer!
        (& alice)
        (buf.as-bytes (& malformed))
        (&mut first)
        (& second))
      (set! malformed (buf.set! malformed 0 (cast 2 : u8)))
      (reject-peer!
        (& alice)
        (buf.bytes-slice-view (buf.as-bytes (& malformed)) 0 65)
        (&mut first)
        (& second))
      (set! malformed (buf.set! malformed 0 (cast 4 : u8)))
      ;; Flip an interior bit of Y. This cannot produce the opposite Y:
      ;; because p is odd, the opposite Y has a different low bit.
      (set!
        malformed
        (buf.set! malformed 63 (bit-xor (buf.bytes-ref valid 63) (cast 1 : u8))))
      (reject-peer!
        (& alice)
        (buf.bytes-slice-view (buf.as-bytes (& malformed)) 0 65)
        (&mut first)
        (& second))
      (for [i (iterator.range 1 33)]
        (set! malformed (buf.set! malformed i (cast 255 : u8))))
      (reject-peer!
        (& alice)
        (buf.bytes-slice-view (buf.as-bytes (& malformed)) 0 65)
        (&mut first)
        (& second)))
    (require-agreement! (& alice) (ecdh.public-share (& bob)) (&mut first))
    (equal-secrets (& first) (& second)))
  42)