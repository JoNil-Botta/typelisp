;; #10290: `(& (deref (deref x)))` borrows through the parameter's referent,
;; so replacing the box in place while that borrow is live conflicts with it.
(import stdlib.arena)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [x : (in r (&mut r (Box i64)))]) : i64
  (let
    [v (& (deref (deref x)))]
    (set! (deref x) (box 7))
    (deref v)))

(define (main) : i64
  0)