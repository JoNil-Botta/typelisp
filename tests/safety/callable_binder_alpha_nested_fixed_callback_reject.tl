;; #9090: the binding's callback type is fixed to the outer `y`, but the lambda
;; needs a callback that owns `b`: it calls it with a local. Choosing `a` as `y`
;; must not choose the nested `b` too.
(define (main) : i64
  (let
    [h : (-> (& y i64) (-> (& y i64) i64) i64)
      (lambda ([p : (& a i64)] [cb : (-> (& b i64) i64)]) : i64
        (let
          [z : i64 3]
          (cb (& z))))]
    0))