;; A `let` owner passed by value to a helper that discharges it (#6947).
(import stdlib.sync)
(import (sync.channel i64) as nums)

(define (sink [c : nums.Channel]) : i64
  (nums.release c)
  0)

(define (main) : i64
  (match (nums.create 1)
    [(CreateErr _) 1]
    [(CreateOk channel)
      (let
        [held : nums.Channel channel]
        (sink held))]))