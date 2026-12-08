;; A closure capturing a loop-iteration local is carried out of the loop.
(define (zero) : i64
  0)

(define (main) : i64
  (let
    [f : (-> i64) zero]
    [i : i64 0]
    (while (< i 3)
      (let
        [n : i64 (+ i 40)]
        [r : (& n i64) (& n)]
        (set!
          f
          (lambda () : i64
            (deref r))))
      (set! i (+ i 1)))
    (f)))