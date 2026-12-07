;; A closure capturing a `for` element reference outlives the borrowed array.
(define (zero) : i64
  0)

(define (main) : i64
  (let
    [f : (-> i64) zero]
    (let
      [items : (Array i64 2) (array 42 1)]
      (for [x (& items)]
        (set!
          f
          (lambda () : i64
            (deref x)))))
    (f)))