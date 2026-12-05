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
    [(Failed (Empty)) 0]
    [(Failed (InvalidDigit _)) 1]))

(define (main) : i64
  0)