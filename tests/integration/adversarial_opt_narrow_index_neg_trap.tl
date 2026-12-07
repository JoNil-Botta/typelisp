;; #7063 red-team control: an index (cast (cast i : i8) : i64) goes negative at i = 128 and traps the bounds check.
(define (f [a : (& (Array i64 256))] [n : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! s (+ s (array-ref a (cast (cast i : i8) : i64))))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (let
    [a : (Array i64 256) (make-array i64 256)]
    (f (& a) 200)))