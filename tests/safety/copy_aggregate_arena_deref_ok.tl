;; A whole deref of a plain Copy struct out of an arena carries no region tag,
;; like a scalar field read (#8585).
(defstruct Pair
  (x i64)
  (y i64))

(define (mk) : Pair
  (Pair 40 2))

(define (main) : i64
  (let
    [slot : Pair (Pair 0 0)]
    (with-arena
      r
      (let
        [v : Pair (mk)]
        (set! slot (deref (& v)))))
    (+ slot.x slot.y)))