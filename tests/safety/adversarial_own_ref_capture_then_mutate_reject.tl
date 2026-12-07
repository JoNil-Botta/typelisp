;; A closure capturing a reference keeps the place borrowed.
(define (main) : i64
  (let
    [x : i64 1]
    [r : (& x i64) (& x)]
    [f : (-> i64)
      (lambda () : i64
        (deref r))]
    (set! x 5)
    (f)))