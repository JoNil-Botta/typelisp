;; #10288: an owning local's reference ends with the arena.
(import stdlib.arena)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [y x]
    (arena.destroy-safe! owner)
    (deref y)))

(define (main) : i64
  0)