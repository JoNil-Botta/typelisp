;; The body must reject the store even without any calls in this module.
(import stdlib.arena)

(define (put [dst : (&mut arena.Arena)] [a : arena.Arena]) : unit
  (set! (deref dst) a))

(define (main) : i64
  0)