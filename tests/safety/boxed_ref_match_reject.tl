;; #10433: matching `(box c)` moves the `&mut` out of the box, so it writes the
;; referent that `p` reborrows while `p` is still live (Rust E0505).
(define (g [y : (&mut t i64)]) : i64
  (let
    [b (box y)]
    [p (&mut (deref (deref b)))]
    (match b
      [(box c)
        (begin
          (set! (deref c) 5)
          (set! (deref p) 3)
          (deref c))])))

(define (main) : i64
  (let
    [s : i64 1]
    (g (&mut s))))