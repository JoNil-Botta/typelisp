;; #10290: a borrow of the contents of the box the parameter refers to is a
;; borrow of the parameter's referent, so a `&mut` helper call that replaces
;; the box while that borrow is live conflicts with it: the helper frees the
;; box `v` still reads.
(import stdlib.arena)

(define (swap [a : (&mut q (Box i64))]) : unit
  (set! (deref a) (box 7)))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [x : (in r (&mut r (Box i64)))]) : i64
  (let
    [v (& (deref (deref x)))]
    (swap x)
    (deref v)))

(define (main) : i64
  0)