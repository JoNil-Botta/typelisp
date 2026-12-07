;; A move in one cond branch is a move after the join.
(import stdlib.string)

(define (eat [s : String]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (let
    [s : String (string.int->string 123)]
    [n : i64 (string.string-length (& s))]
    (cond [(= n 1) 0] [(= n 3) (eat s)] [else 2])
    (eat s)))