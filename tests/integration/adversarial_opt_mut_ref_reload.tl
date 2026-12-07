;; #7063 red-team control: Reads through a `&mut` in a loop that also writes through it see every write.
(define (step [p : (&mut i64)] [n : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! s (+ s (deref p)))
      (set! (deref p) (+ (deref p) 3))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (let
    [x : i64 1]
    [r : i64 (step (&mut x) 5)]
    (+ r x)))