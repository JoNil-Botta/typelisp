;; #9098: a lambda that owns its lifetime leaves the let it was written in.
(define (main) : i64
  (let
    [f
      (let
        [x : i64 40]
        (lambda ([q : (& fresh i64)]) : i64
          (+ (deref q) x)))]
    [y : i64 2]
    (f (& y))))