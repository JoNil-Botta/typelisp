;: A native macro that dispatches on `(type-kind (comptime.expr-type v))`
;: reports its operand's own type error, not a native status.
(import stdlib.math)

(define (main) : i64
  (let
    [pointer : (Ptr i64) (ptr-null : (Ptr i64))]
    (begin
      (math.exp (cast (ptr->int pointer) : f64))
      0)))