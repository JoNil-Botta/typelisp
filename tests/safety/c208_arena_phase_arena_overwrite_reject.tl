;; #10947: a phase's owner field is opaque, so safe code can neither retarget
;; the phase at another arena nor read out an unbranded copy of its owner.
(import stdlib.arena)

(define (main) : i64
  (let
    [a (arena.make)]
    [b (arena.make)]
    [p (arena.phase a)]
    (set! p.arena b)
    (arena.rewind-safe! p)
    42))