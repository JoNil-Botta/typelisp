;; A generated option of a generated option matches through both layers.
(import stdlib.option)
(import (option.option i64) as oi)
(import (option.option oi.Option) as ooi)

(define (main) : i64
  (match (ooi.some (oi.some 7))
    [(Some (Some v)) v]
    [(Some (None)) 1]
    [None 2]))