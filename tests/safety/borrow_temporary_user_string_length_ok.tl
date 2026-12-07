(define (word) : String
  "#x")

(define (string-length [_s : (& str)]) : i64
  99)

(define (main) : i64
  (if (= (string-length (& (word))) 99)
    42
    1))