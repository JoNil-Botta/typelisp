;; #9098: a lambda that owns its lifetime and captures nothing leaves the
;; with-arena it was written in.
(define (main) : i64
  (let
    [f
      (with-arena
        r
        (lambda ([q : (& i64)]) : i64
          (+ (deref q) 40)))]
    [y : i64 2]
    (f (& y))))