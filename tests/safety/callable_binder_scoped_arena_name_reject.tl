;; #9098: a lambda fixed to a with-arena region cannot leave that arena.
(define (main) : i64
  (let
    [y : i64 2]
    [f
      (with-arena
        r
        (lambda ([q : (& r i64)]) : i64
          (deref q)))]
    (f (& y))))