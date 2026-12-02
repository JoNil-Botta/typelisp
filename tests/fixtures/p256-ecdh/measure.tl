;; Measure native production entry points. Single isolates one operation for
;; instruction/stack profiling. Otherwise run 64 iterations for timing.
(import stdlib.crypto_p256_ecdh as ecdh)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.profile)

(define (require-pair [result : ecdh.KeyGenResult]) : ecdh.KeyPair
  (match result
    [(KeyGenOk pair) pair]
    [(KeyGenErr _) (io.panic "P-256 measurement key generation")]))

(define (keygen)
  (:export-symbol "bench_p256_keygen") : unit
  (ecdh.close-key-pair (require-pair (ecdh.generate))))

(define (agreement
  [key : (& ecdh.KeyPair)]
  [peer : (& bytes)]
  [out : (&mut secret.SecretFixed)])
  (:export-symbol "bench_p256_agreement") : unit
  (match (ecdh.agree! key peer out)
    [(DeriveOk) unit]
    [(DeriveErr _) (io.panic "P-256 measurement agreement")]))

(define (iterations) : i64
  (cfg single 1 64))

(define (report [start : i64] [peak : i64]) : unit
  (let
    [end (profile.now-ticks)]
    (io.println
      "{} operations, {} elapsed ticks, {} ticks/sec, {} added arena peak bytes"
      (iterations)
      (- end start)
      (profile.ticks-per-second)
      peak)))

(define (main) : i64
  (cfg
    agreement
    (with
      ([own (require-pair (ecdh.generate)) ecdh.close-key-pair]
        [peer (require-pair (ecdh.generate)) ecdh.close-key-pair]
        [sink (secret.fixed-zero (secret.Secret32)) secret.close-fixed])
      (profile.alloc-reset-peak)
      (let
        [baseline (profile.alloc-live)]
        [start (profile.now-ticks)]
        (for [_ (iterator.range 0 (iterations))]
          (agreement (& own) (ecdh.public-share (& peer)) (&mut sink)))
        (report start (- (profile.alloc-peak) baseline))))
    (let
      [_reset (profile.alloc-reset-peak)]
      [baseline (profile.alloc-live)]
      [start (profile.now-ticks)]
      (for [_ (iterator.range 0 (iterations))]
        (with-arena scratch (keygen)))
      (report start (- (profile.alloc-peak) baseline))))
  0)