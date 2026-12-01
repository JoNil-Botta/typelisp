;; #9508 (q13), #9256: a `box` element holding a reference of an invalidated
;; brand under a body lifetime cannot be read after the arena ends.
(import stdlib.arena)

(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (& r i64)]) : i64
  (let
    [k : i64 5]
    [b : (Box (& k i64)) (box x)]
    (begin
      (arena.destroy-safe! owner)
      (deref (deref b)))))

(define (main) : i64
  0)