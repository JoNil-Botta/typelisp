(defenum Side
  (Left)
  (Right))

(defenum SlicePair
  (:lifetimes r)
  (Pair Side (& r (Slice i64))))

(define (slice-score [pair : (SlicePair r)]) : i64
  (match pair
    [(Pair (Left) _) 1]
    ;; Right with a length of one is missing.
    [(Pair (Right) (or (slice) (slice _ _ & _))) 2]))

(define (main) : i64
  0)