(defenum ParseError
  (Empty)
  (InvalidDigit i64)
  (Overflow))

(defenum ParseResult
  (Parsed i64)
  (Failed ParseError))

(define (value [result : ParseResult]) : i64
  (match result
    [(Parsed n) n]
    [(Failed (ParseError.Empty)) 1]
    [(Failed (InvalidDigit n)) n]
    [(Failed (Overflow)) 3]))

(defenum Side
  (Left)
  (Right))

(defenum PairResult
  (Pair Side Side))

(define (score [result : PairResult]) : i64
  (match result
    [(Pair (Left) _) 4]
    [(or (Pair (Right) (Left)) (Pair (Right) (Right))) 5]))

(define (main) : i64
  (if (and
    (= (value (Parsed 17)) 17)
    (= (value (Failed (Empty))) 1)
    (= (value (Failed (InvalidDigit 2))) 2)
    (= (value (Failed (Overflow))) 3)
    (= (score (Pair (Left) (Left))) 4)
    (= (score (Pair (Left) (Right))) 4)
    (= (score (Pair (Right) (Left))) 5)
    (= (score (Pair (Right) (Right))) 5))
    42
    1))