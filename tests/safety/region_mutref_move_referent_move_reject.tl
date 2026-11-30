;; #9536: the reference moves, never its move-only referent.
(import stdlib.arena)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r String))]) : i64
  (let
    [taken : String (deref x)]
    (arena.destroy-safe! owner)
    0))

(define (main) : i64
  0)