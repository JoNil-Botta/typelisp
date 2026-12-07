;; One template instantiated with two modules' same-named structs makes two instances.
(import adversarial_types_dep_a as ma)
(import adversarial_types_dep_b as mb)

(define (ident [comptime T : type] [x : T]) : T
  x)

(define (main) : i64
  (let
    [a : ma.Thing (ident (type ma.Thing) (ma.Thing 40))]
    [b : mb.Thing (ident (type mb.Thing) (mb.Thing 1 1))]
    (+ a.a (+ b.p b.q))))