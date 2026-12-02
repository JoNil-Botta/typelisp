;; Measure isolated derivations for three scalar classes. The fixture data is public.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_p256 as p)
(import stdlib.crypto_p256_secret as curve)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.time)

(define (measure [class : i64] [peer : (& bytes)]) : unit
  (let
    [raw (secret.fixed-zero (secret.Secret32))]
    (match (unsafe
      (secret.fixed-write-pointer (&mut raw) 0 32))
      [(SecretWriteErr _) (test.assert-true false "benchmark input")]
      [(SecretWriteOk data)
        (for [i (iterator.range 0 32)]
          (unsafe
            (ptr-write!
              (ptr-offset data i)
              (cast
                (cond
                  [(= class 1) 127]
                  [(and (= class 2) (= i 0)) 128]
                  [(= i 31) 1]
                  [else 0])
                : u8))))])
    (match (curve.private-scalar raw)
      [(ScalarErr _) (test.assert-true false "benchmark scalar")]
      [(ScalarOk owned)
        (with
          ([key owned curve.close-scalar]
            [sink (secret.fixed-zero (secret.Secret32)) secret.close-fixed])
          (let
            [start (time.ms-or (time.monotonic-ms) -1)]
            (for [i (iterator.range 0 (cfg single 1 32))]
              (match (curve.generator-share (& key))
                [(ShareOk _) unit]
                [(ShareErr _) (test.assert-true false "generator")]))
            (let
              [middle (time.ms-or (time.monotonic-ms) -1)]
              (for [i (iterator.range 0 (cfg single 1 32))]
                (match (curve.peer-x! (& key) peer (&mut sink))
                  [(DeriveOk) unit]
                  [(DeriveErr _) (test.assert-true false "peer")]))
              (let
                [end (time.ms-or (time.monotonic-ms) -1)]
                (test.assert-true
                  (and (>= start 0) (>= middle start) (>= end middle))
                  "clock")
                (io.println "class {} generator ms {}" class (- middle start))
                (io.println "class {} peer ms {}" class (- end middle))))))])))

(define (main) : i64
  (let
    [g (p.point-generator)]
    [encoded (p.public-point-to-bytes (p.P256PublicPoint g.x g.y))]
    (for [class (iterator.range 0 3)]
      (measure class (buf.as-bytes (& encoded)))))
  0)