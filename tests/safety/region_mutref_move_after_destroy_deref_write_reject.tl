;; #9536: a write through the parameter's reference after its arena ended.
(import stdlib.arena)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (begin
    (arena.destroy-safe! owner)
    (set! (deref x) 5)
    0))

(define (main) : i64
  0)