;; A wrapping i8 loop index traps when it goes negative.
(define (main) : i64
  (let
    [a : (Array i64 200) (make-array i64 200)]
    [s : i64 0]
    [i : i8 (cast 0 : i8)]
    [n : i64 0]
    (while (< n 150)
      (set! s (+ s (array-ref a i)))
      (set! i (+ i (cast 1 : i8)))
      (set! n (+ n 1)))
    s))