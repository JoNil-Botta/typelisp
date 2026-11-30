;; #9098: the callback type owns `o1` and `o2` apart. `pick` has one lifetime in
;; both places and in its result, so it could return the `o2` argument as `o1`.
(define (pick [x : (& a i64)] [y : (& a i64)]) : (& a i64)
  y)

(define (app
  [callback : (-> (& o1 i64) (& o2 i64) (& o1 i64))]
  [far : (& l i64)]) : (& l i64)
  (let
    [g
      (lambda ([p : (& m i64)] [q : (& n i64)]) : (& m i64)
        (callback p q))]
    [x : i64 7]
    (g far (& x))))

(define (main) : i64
  (let
    [v : i64 42]
    (deref (app pick (& v)))))