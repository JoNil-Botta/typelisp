(import fam)
(import pkg.alias_use)

(fam.gen gen-str)

(define (run) : i64
  (+ (alias_use.use-gen 'x') 38))