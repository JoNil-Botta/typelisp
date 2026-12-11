;; #8750: cross-module mutable borrow of a foreign global array element stays rejected.
(import foreign_global_dep.slots)

(define (main) : i64
  (let
    [p (&mut (array-ref slots 0))]
    (deref p)))