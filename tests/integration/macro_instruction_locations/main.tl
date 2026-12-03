(import outer)
(import stdlib.io)
(import stdlib.string)

(defmacro (local-ratio [divisor : Expr]) : Expr
  `(+ 1 (/ 87 ,divisor)))

(define (evaluate [inner : i64] [caller : i64] [outer : i64]) : i64
  (outer.mixed inner (/ 84 caller) outer))

(define (main) : i64
  (let
    [inner : i64 (string.>int (io.arg 1))]
    [caller : i64 (string.>int (io.arg 2))]
    [outer : i64 (string.>int (io.arg 3))]
    [local : i64 (string.>int (io.arg 4))]
    (+ (evaluate inner caller outer) (local-ratio local))))