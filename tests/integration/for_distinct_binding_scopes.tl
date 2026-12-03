(define (main) : i64
  (let
    [total : i32 0]
    (for [x (array 1 2)]
      [y : i32 (array 3 4 5)]
      (for [x (array 10)]
        (+= total x))
      (+= total (* x y)))
    (cast total : i64)))