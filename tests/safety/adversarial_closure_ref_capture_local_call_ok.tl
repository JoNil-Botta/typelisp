;; A local reference-capturing closure may be called in scope.
(define (main) : i64
  (let
    [n : i64 41]
    [r : (& n i64) (& n)]
    [f : (-> i64)
      (lambda () : i64
        (+ (deref r) 1))]
    (f)))