(defenum Side
  (Left)
  (Right))

(defenum Choice
  (First Side)
  (Second))

(defenum SlicePair
  (:lifetimes r)
  (Pair Side (& r (Slice Choice))))

(define (score [pair : (SlicePair r)]) : i64
  (match pair
    [(Pair (Left) _) 1]
    [(Pair (Right) (or (slice) (slice (or (First (Left)) (Second)) & _))) 2]))

(define (main) : i64
  0)