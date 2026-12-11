;; The flat case through dotted module paths: the generated name is reached
;; through the `alias_gen` import alias of `pkg.alias_gen` (#11320).
(import pkg.alias_gen)

(define (main) : i64
  (alias_gen.run))