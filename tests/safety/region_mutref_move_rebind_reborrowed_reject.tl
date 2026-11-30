;; #10290: assigning another reference to the parameter does not end a mutable
;; reborrow of its first referent, as for a plain `(&mut r T)` parameter. When
;; `c` is false the later write goes to the place `m` still refers to.
(import stdlib.arena)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [c : bool]
  [x : (in r (&mut r i64))]
  [y : (in r (&mut r i64))]) : i64
  (let
    [m (&mut (deref x))]
    (when c (set! x y))
    (set! (deref x) 9)
    (set! (deref m) 1)
    (deref m)))

(define (main) : i64
  0)