;; A field borrow does not step through a reference held in a box: the box's
;; reference can be moved out while the field stays borrowed, leaving `p` and
;; `c` aliased, and the move check does not see it yet (#10433).
(defstruct S
  (b i64))

(define (g [y : (&mut t S)]) : i64
  (let
    [b (box y)]
    [p (&mut (deref b).b)]
    [c (deref b)]
    (set! (deref c).b 5)
    (set! (deref p) 3)
    (deref c).b))

(define (main) : i64
  0)