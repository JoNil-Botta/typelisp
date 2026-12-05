(defenum Choice
  (First bool)
  (Second bool)
  (Third bool))

(defenum ChoicePair
  (Wrap Choice bool))

(define (score [pair : ChoicePair]) : i64
  (match pair
    [(Wrap (or (First true) (Second true)) _) 1]
    [(Wrap (or (First false) (Second false)) true) 2]
    [(Wrap (First false) false) 3]
    ;; Second false with a false second field is missing.
    [(Wrap (Third _) _) 4]))

(define (main) : i64
  0)