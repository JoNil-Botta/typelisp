(defenum Choice
  (Empty)
  (Number i64))

(define (main) : i64
  (let
    [outer : Choice Choice.Empty]
    (with-arena
      r
      (let
        [n : (in r i64) 3]
        (set! outer (Choice.Number n))))
    0))