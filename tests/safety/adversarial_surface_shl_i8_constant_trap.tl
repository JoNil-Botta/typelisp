;; Constant folding keeps the narrow shift trap.
(define (main) : i64
  (cast (shl (cast 1 : i8) 8) : i64))