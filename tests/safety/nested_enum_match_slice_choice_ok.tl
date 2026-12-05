(defenum Side
  (Left)
  (Right))

(defenum Choice
  (First Side)
  (Second))

(defenum SlicePair
  (:lifetimes r)
  (Pair Side (& r (Slice Choice))))

(define (choice-score [choice : Choice]) : i64
  (match choice
    [(or (First (Left)) (First (Right)) (Second)) 3]))

(define (score [pair : (SlicePair r)]) : i64
  (match pair
    [(Pair (Left) _) 1]
    [(Pair
        (Right)
        (or (slice) (slice (or (First (Left)) (First (Right)) (Second)) & _)))
      2]))

(define (partial-score [pair : (SlicePair r)]) : i64
  (match pair
    [(Pair (Left) _) 1]
    [(Pair (Right) (or (slice) (slice (or (First (Left)) (Second)) & _))) 2]
    [_ 9]))

(define (pair [side : Side] [items : (& r (Slice Choice))]) : (SlicePair r)
  (Pair side items))

(define (main) : i64
  (let
    [items : (Array Choice 3) (array (First (Left)) (First (Right)) (Second))]
    (if (and
      (= (choice-score (First (Right))) 3)
      (= (score (pair (Left) (& items))) 1)
      (= (score (pair (Right) (slice-view items 0 0))) 2)
      (= (score (pair (Right) (& items))) 2)
      (= (score (pair (Right) (slice-view items 1 2))) 2)
      (= (score (pair (Right) (slice-view items 2 1))) 2)
      (= (partial-score (pair (Right) (slice-view items 0 0))) 2)
      (= (partial-score (pair (Right) (& items))) 2)
      (= (partial-score (pair (Right) (slice-view items 1 2))) 9)
      (= (partial-score (pair (Right) (slice-view items 2 1))) 2))
      42
      0)))