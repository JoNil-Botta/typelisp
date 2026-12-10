;; macro_defdispatch_variant.tl - a generated `defdispatch` names a hand-written
;; variant through its hygienic identity (#10623).
(define (a [x : i64]) : i64
  (* x 2))

(defmacro (gen) : Decls
  `(defdispatch twice (scalar a)))

(gen)

(define (main) : i64
  (twice 3))