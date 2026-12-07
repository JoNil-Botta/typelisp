;; substring start plus length overflow traps.
(import stdlib.string)

(define g : i64
  0)

(define (main) : i64
  (set! g 9223372036854775807)
  (string-length (string.substring "abcdef" 2 g)))