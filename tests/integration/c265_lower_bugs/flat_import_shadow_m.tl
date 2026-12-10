;; flat_import_shadow_m.tl - Named module whose local `len` shadows a flat generated import (#10696).
(module flat_import_shadow_m)

(import flat_import_shadow_gen as gen)
(import (gen.gen-b "b"))

(define (len [x : i64]) : i64
  (+ x 1))

(define (val) : i64
  (len 20))

(define (from-flat) : i64
  (from-gen 0))