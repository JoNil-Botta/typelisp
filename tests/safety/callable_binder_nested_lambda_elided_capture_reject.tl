;; #9098: a nested lambda's elided input lifetime is not the enclosing
;; lambda's either.
(define (main) : i64
  (let
    [x : i64 1]
    ((lambda ([p : (& i64)]) : i64
        (let
          [y : i64 2]
          (deref
            ((lambda ([q : (& i64)]) : (& i64)
                p)
              (& y)))))
      (& x))))