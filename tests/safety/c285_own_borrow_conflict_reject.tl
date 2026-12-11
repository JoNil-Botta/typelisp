;; Adversarial check: mutating a local while a shared borrow is still live.
(define (write-both [m : (&mut m i64)] [r : (& r i64)]) : i64
  (set! (deref m) (+ (deref r) 1))
  (deref r))

(define (main) : i64
  (let
    [x : i64 10]
    [r (& x)]
    (write-both (&mut x) r)))