;; #10290: assigning another reference to the parameter does not end a borrow
;; of its first referent, as for a plain `(&mut r T)` parameter. When `c` is
;; false the later write replaces the box `v` still reads.
(import stdlib.arena)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [c : bool]
  [x : (in r (&mut r (Box i64)))]
  [y : (in r (&mut r (Box i64)))]) : i64
  (let
    [v (& (deref (deref x)))]
    (when c (set! x y))
    (set! (deref x) (box 9))
    (deref v)))

(define (main) : i64
  0)