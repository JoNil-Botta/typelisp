(import fam)
(import flat_use)

(fam.gen gen-str)

(define (run) : i64
  (+ (flat_use.use-gen 'x') 38))