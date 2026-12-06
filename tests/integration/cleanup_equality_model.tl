(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:opaque)))

(define (owner [n : i64]) : Owner
  (Owner n))

(define (eq-owner [a : (& Owner)] [b : (& Owner)]) : bool
  (= a.n b.n))