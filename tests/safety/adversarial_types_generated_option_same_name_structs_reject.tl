;; An option over one module's `Thing` is not an option over another module's `Thing`.
(import stdlib.option)
(import adversarial_types_dep_a as ma)
(import adversarial_types_dep_b as mb)
(import (option.option ma.Thing) as oa)
(import (option.option mb.Thing) as ob)

(define (main) : i64
  (let
    [x : oa.Option (ob.some (mb.Thing 1 1))]
    (match x
      [(Some t) t.a]
      [None 0])))