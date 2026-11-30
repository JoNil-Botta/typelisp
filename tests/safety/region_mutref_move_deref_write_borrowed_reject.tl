;; #10290: a write through `(deref x)` of the parameter is a write to its
;; referent, as for a plain `(&mut r T)` parameter, so it conflicts with a live
;; borrow of that referent.
(import stdlib.arena)

(define (exercise [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [v (& (deref x))]
    (set! (deref x) 1)
    (deref v)))

(define (main) : i64
  0)