(defenum Side
  (Left)
  (Right))

(defenum SlicePair
  (:lifetimes r)
  (Pair Side (& r (Slice i64))))

(define (slice-score [pair : (SlicePair r)]) : i64
  (match pair
    [(Pair (Left) _) 1]
    [(Pair (Right) (or (slice) (slice _ & _))) 2]))

(defenum Choice
  (First bool)
  (Second bool)
  (Third bool))

(defenum ChoicePair
  (Wrap Side Choice))

(define (choice-score [pair : ChoicePair]) : i64
  (match pair
    [(Wrap (or (Left) (Right)) (or (First true) (Second true))) 3]
    [(Wrap (or (Left) (Right)) (or (First false) (Second false))) 4]
    [(Wrap (or (Left) (Right)) (Third _)) 5]))

(define (slice-pair [side : Side] [items : (& r (Slice i64))]) : (SlicePair r)
  (Pair side items))

(define (main) : i64
  (let
    [items : (Array i64 1) (array 7)]
    (if (and
      (= (slice-score (slice-pair (Left) (& items))) 1)
      (= (slice-score (slice-pair (Right) (slice-view items 0 0))) 2)
      (= (slice-score (slice-pair (Right) (& items))) 2)
      (= (choice-score (Wrap (Left) (First true))) 3)
      (= (choice-score (Wrap (Right) (Second false))) 4)
      (= (choice-score (Wrap (Right) (Third true))) 5))
      42
      1)))