;; A by-value parameter of a cleanup-owning type owns its obligation (#6947):
;; a function that ignores it is rejected.
(import stdlib.sync)
(import (sync.channel i64) as nums)

(define (sink [c : nums.Channel]) : i64
  0)

(define (main) : i64
  0)