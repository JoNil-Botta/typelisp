(import stdlib.sync)

(define (drop-number [_number : i64]) : unit
  unit)

(defstruct Resource
  (:cleanup drop-resource)
  (number i64 (:cleanup drop-number)))

(import (sync.mutex Resource) as cell)

(define (main) : i64
  0)