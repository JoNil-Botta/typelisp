;; #10290: `(& (deref x))` borrows the parameter's referent, as for a plain
;; `(&mut r T)` parameter, so a `&mut` helper call that reborrows the parameter
;; while that borrow is live conflicts with it.
(import stdlib.arena)

(define (bump [a : (&mut q i64)]) : unit
  (set! (deref a) 7))

(define (exercise [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [v (& (deref x))]
    (bump x)
    (deref v)))

(define (main) : i64
  0)