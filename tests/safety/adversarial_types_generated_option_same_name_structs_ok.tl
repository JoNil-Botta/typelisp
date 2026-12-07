;; Options generated for two modules' same-named structs keep each struct's layout.
(import stdlib.option)
(import adversarial_types_dep_a as ma)
(import adversarial_types_dep_b as mb)
(import (option.option ma.Thing) as oa)
(import (option.option mb.Thing) as ob)

(define (main) : i64
  (let
    [x : oa.Option (oa.some (ma.Thing 40))]
    [y : ob.Option (ob.some (mb.Thing 1 1))]
    (+
      (match x
        [(Some t) t.a]
        [None 0])
      (match y
        [(Some t) (+ t.p t.q)]
        [None 0]))))