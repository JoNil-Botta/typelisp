(import stdlib.string)

(define (word) : String
  "#ab")

(define (char-at [_s : (& str)] [_i : i64]) : char
  'Z')

(define (string-length [_s : (& str)]) : i64
  77)

(define (local-char) : char
  (char-at (& (word)) 0))

(define (local-len) : i64
  (string-length (& (word))))