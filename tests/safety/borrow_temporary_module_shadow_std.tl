(import stdlib.string)

(define (word) : String
  "#ab")

(define (std-char) : char
  (char-at (& (word)) 0))

(define (std-len) : i64
  (string-length (& (word))))