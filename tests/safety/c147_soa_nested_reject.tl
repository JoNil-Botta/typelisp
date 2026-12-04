(import stdlib.soa)

(defstruct Inner
  (a f32))

(defstruct Outer
  (x f32)
  (inner Inner))

(import (soa.soa Outer) as outer_soa)

(define (main) : i64
  0)