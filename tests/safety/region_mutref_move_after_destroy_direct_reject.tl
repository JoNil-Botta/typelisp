;; #9536: the parameter's reference ends with its arena.
(import stdlib.arena)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (begin
    (arena.destroy-safe! owner)
    (deref x)))

(define (main) : i64
  0)