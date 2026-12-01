;; #10288: a local bound from an `if` whose branches both yield an owned
;; reference owns it.
(import stdlib.arena)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [x : (in r (&mut r i64))]
  [z : (in r (&mut r i64))]
  [first? : bool]) : i64
  (let
    [y
      (if first?
        x
        z)]
    [v (& (deref y))]
    (set! (deref y) 1)
    (deref v)))

(define (main) : i64
  0)