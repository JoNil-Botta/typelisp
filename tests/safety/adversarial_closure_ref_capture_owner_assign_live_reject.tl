;; The captured referent is reassigned while the closure is still called later.
(define (main) : i64
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    [f : (-> i64)
      (lambda () : i64
        (deref r))]
    (set! n 1)
    (f)))