;; #9098: a lambda fixed to a let local cannot leave that let, bound or not.
(define (main) : i64
  (let
    [y : i64 2]
    ((let
        [x : i64 1]
        (lambda ([q : (& x i64)]) : i64
          (deref q)))
      (& y))))