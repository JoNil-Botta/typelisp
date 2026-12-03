;; #10433: the reborrow `p` of the boxed reference's referent is still live
;; at its use as a call argument after the reference moved out of the box.
(defstruct S
  (b i64))

(define (set3 [p : (&mut S)]) : unit
  (set! (deref p).b 3))

(define (g [y : (&mut t S)]) : i64
  (let
    [b (box y)]
    [p (&mut (deref (deref b)))]
    [c (deref b)]
    (set! (deref c).b 5)
    (set3 p)
    (deref c).b))

(define (main) : i64
  (let
    [s (S 1)]
    (g (&mut s))))