;; #9051: `replace!` through a tuple element projected from a shared-ref call
;; is rejected as a non-mutable storage place.
(define (get-tup [t : (& r (Tuple i64 i64))]) : (& r (Tuple i64 i64))
  t)

(define (main) : i64
  (let
    [t : (Tuple i64 i64) (tuple 10 30)]
    (replace! (tuple-ref (get-tup (& t)) 0) 32)))