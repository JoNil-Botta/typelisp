(defenum S
  (Empty)
  (Full i64))

(define (keep [s : (& S)]) : (& S)
  s)

(define (main) : i64
  (match (keep (& Empty))
    [Empty 0]
    [(Full x) x]))