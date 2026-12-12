(defenum Color
  (Red)
  (Green))

(define (score [v : Color]) : i64
  (match v
    [Red 1]
    [Green 2]))