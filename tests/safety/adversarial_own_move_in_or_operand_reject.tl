;; A move in a short-circuit operand is a conditional move.
(import stdlib.string)

(define (eat [s : String]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (let
    [s : String (string.int->string 123)]
    [c : bool (> (string.string-length (& s)) 5)]
    (when (or c (> (eat s) 1)) unit)
    (string.string-length (& s))))