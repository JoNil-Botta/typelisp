;; #10433: a shared borrow of the boxed reference's referent is still live
;; when the reference moves out of the box and writes through it (Rust E0505).
(define (g [y : (&mut t i64)]) : i64
  (let
    [b (box y)]
    [p (& (deref (deref b)))]
    [c (deref b)]
    (set! (deref c) 5)
    (deref p)))

(define (main) : i64
  (let
    [s : i64 1]
    (g (&mut s))))