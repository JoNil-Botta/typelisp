;; A for loop over a borrowed array blocks element writes.
(define (main) : i64
  (let
    [xs : (Array i64 3) (array 1 2 3)]
    [acc : i64 0]
    (for [x (& xs)]
      (set! (array-ref xs 0) 9)
      (set! acc (+ acc (deref x))))
    acc))