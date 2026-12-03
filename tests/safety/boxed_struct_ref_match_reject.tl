;; #10433: matching `(box (H c))` moves a struct holding a `&mut` out of the box,
;; so it writes the referent that `p` reborrows while `p` is still live.
(defstruct H
  (:lifetimes t)
  (r (&mut t i64)))

(define (g [y : (&mut t i64)]) : i64
  (let
    [b (box (H y))]
    [p (&mut (deref (deref b).r))]
    (match b
      [(box (H c))
        (begin
          (set! (deref c) 5)
          (set! (deref p) 3)
          (deref c))])))

(define (main) : i64
  (let
    [s : i64 1]
    (g (&mut s))))