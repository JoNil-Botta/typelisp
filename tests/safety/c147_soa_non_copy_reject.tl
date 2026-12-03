(import stdlib.soa)

(defstruct Named
  (x f32)
  (name String))

(import (soa.soa Named) as named_soa)

(define (main) : i64
  0)