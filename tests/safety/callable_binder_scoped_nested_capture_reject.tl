;; #9098: a lambda that captures a reference to a let local cannot leave the
;; let inside another lambda.
(define (main) : i64
  (let
    [outer
      (let
        [x : i64 40]
        [rx : (& x i64) (& x)]
        [inner
          (lambda ([q : (& i64)]) : i64
            (+ (deref q) (deref rx)))]
        (lambda ([p : (& i64)]) : i64
          (inner p)))]
    [y : i64 2]
    (outer (& y))))