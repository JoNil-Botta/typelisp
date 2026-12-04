;# Wycheproof eddsa_test.json valid tests that carry a private key (84
;# tests, 51 keys): each seed derives the listed key and re-signs the
;# message to the listed signature, twice. See docs/ed25519.md.
(import stdlib.crypto_ed25519 as ed)
(import stdlib.byte_buf)
(import stdlib.crypto_secret as secret)
(import stdlib.iterator)

(include-bin corpus "ed25519_sign_vectors.bin")

(define failures : i64
  0)

(define (expect [ok : bool]) : unit
  (unless ok (set! failures (+ failures 1))))

(define (byte [offset : i64]) : i64
  (cast (array-ref corpus offset) : i64))

;: True when `length` bytes of the corpus at `offset` equal `actual`.
(define (corpus-equal? [offset : i64] [actual : (& bytes)] [length : i64]) : bool
  (let
    [same : bool true]
    (for [i (iterator.range 0 length)]
      (when
        (!= (array-ref corpus (+ offset i)) (byte_buf.bytes-ref actual i))
        (set! same false)))
    same))

(define (main) : i64
  (let
    [offset : i64 0]
    [records : i64 0]
    (while (< offset (array-length corpus))
      (let
        [length : i64 (+ (byte (+ offset 2)) (* 256 (byte (+ offset 3))))]
        [seed : i64 (+ offset 4)]
        [key : i64 (+ offset 36)]
        [signature : i64 (+ offset 68)]
        [message : i64 (+ offset 132)]
        (match (secret.fixed-from-bytes
          (secret.Secret32)
          (__tl_bytes-view corpus seed 32))
          [(SecretFixedErr _) (expect false)]
          [(SecretFixedOk owned)
            (match (ed.signer-from-seed owned)
              [(Ed25519SignerErr _) (expect false)]
              [(Ed25519SignerOk signer)
                (with
                  ([live signer ed.close-signer])
                  (let
                    [public : (Array u8 32)
                      (ed.public-key-bytes (& (ed.signer-public-key (& live))))]
                    (expect
                      (corpus-equal? key (__tl_bytes-view public 0 32) 32)))
                  (for [_ (iterator.range 0 2)]
                    (match (ed.sign
                      (&mut live)
                      (__tl_bytes-view corpus message length))
                      [(Ed25519SignErr _) (expect false)]
                      [(Ed25519Signed got)
                        (expect
                          (corpus-equal?
                            signature
                            (__tl_bytes-view got 0 64)
                            64))])))])])
        (set! records (+ records 1))
        (set! offset (+ message length))))
    (expect (= records 84)))
  (if (= failures 0)
    42
    1))