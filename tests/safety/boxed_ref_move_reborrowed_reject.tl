;; #10433: moving a `&mut` out of a box takes the reference, so it writes the
;; referent that `p` reborrows while `p` is still live (Rust E0505). Accepted,
;; `p` and `c` would be two live exclusive references to one place.
(defstruct S
  (b i64))

(define (g [y : (&mut t S)]) : i64
  (let
    [b (box y)]
    [p (&mut (deref (deref b)))]
    [c (deref b)]
    (set! (deref c).b 5)
    (set! (deref p).b 3)
    (deref c).b))

(define (main) : i64
  (let
    [s (S 1)]
    (g (&mut s))))