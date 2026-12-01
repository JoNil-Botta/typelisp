;; A whole element read of a plain Copy struct out of an arena-allocated array
;; carries no region tag, like a scalar element read (#8585).
(defstruct Pair
  (x i64)
  (y i64))

(define (main) : i64
  (let
    [slot : Pair (Pair 0 0)]
    (with-arena
      r
      (let
        [v : (__tl_dyn-array Pair) (__tl_make-array (Pair 40 2))]
        (set! slot (array-ref v 0))))
    (+ slot.x slot.y)))