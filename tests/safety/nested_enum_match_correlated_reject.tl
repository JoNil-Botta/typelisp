(defenum Side
  (Left)
  (Right))

(defenum PairResult
  (Pair Side Side))

;; Each column includes both variants, but both mixed pairs are missing.
(define (score [result : PairResult]) : i64
  (match result
    [(Pair (Left) (Left)) 1]
    [(Pair (Right) (Right)) 2]))

(define (main) : i64
  0)