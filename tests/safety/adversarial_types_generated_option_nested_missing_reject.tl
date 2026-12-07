;; A nested match over a generated option of a generated option must cover the inner None.
(import stdlib.option)
(import (option.option i64) as oi)
(import (option.option oi.Option) as ooi)

(define (main) : i64
  (match (ooi.some (oi.none))
    [(Some (Some v)) v]
    [None 2]))