(import foreign)
(import stdlib.io)
(import stdlib.string)

(define (tail-ratio [divisor : i64]) : i64
  (foreign.typed-ratio divisor))

(define (non-tail-ratio [divisor : i64]) : i64
  (+ 1 (foreign.typed-ratio divisor)))

(define (main) : i64
  (let
    [divisor : i64 (string.>int (io.arg 1))]
    (if (= (io.arg-count) 2)
      (tail-ratio divisor)
      (non-tail-ratio divisor))))