(import stdlib.string)

(define (word) : String
  "#xyz")

(define (main) : i64
  (string.string-length (string.trim-view (& (word)))))