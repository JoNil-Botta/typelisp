;; An inclusive loop bound reaching the length traps at every opt level.
(define (main) : i64
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    [s : i64 0]
    [i : i64 0]
    (while (<= i 4)
      (set! s (+ s (array-ref a i)))
      (set! i (+ i 1)))
    s))