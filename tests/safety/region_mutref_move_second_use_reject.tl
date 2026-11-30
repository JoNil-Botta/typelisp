;; #9536: the annotated local took the reference; the parameter is empty.
(import stdlib.arena)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [alias : (&mut r i64) x]
    [first : i64 (deref alias)]
    [second : i64 (deref x)]
    (arena.destroy-safe! owner)
    (+ first second)))

(define (main) : i64
  0)