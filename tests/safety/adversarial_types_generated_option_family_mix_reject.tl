;; Options generated for i64 and i32 are distinct types.
(import stdlib.option)
(import (option.option i64) as oi)
(import (option.option i32) as o32)

(define (take [o : oi.Option]) : i64
  (oi.value-or o 0))

(define (main) : i64
  (take (o32.some (cast 5 : i32))))