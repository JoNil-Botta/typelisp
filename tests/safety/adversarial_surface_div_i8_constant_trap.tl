;; Constant folding keeps the narrow division trap.
(define (main) : i64
  (cast (/ (cast -128 : i8) (cast -1 : i8)) : i64))