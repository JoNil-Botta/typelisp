;; #9051: `replace!` through a struct field projected from a shared-ref call is
;; rejected as a non-mutable storage place.
(defstruct Pair
  (left i64)
  (right i64))

(define (get-pair [p : (& r Pair)]) : (& r Pair)
  p)

(define (main) : i64
  (let
    [p : Pair (Pair 10 30)]
    (replace! (get-pair (& p)).left 32)))