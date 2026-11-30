;; #9098: a closure forwards its arguments through a function value whose type
;; owns `o1` and `o2`; `first` owns both of its lifetimes, so it is accepted and
;; the result is tied to `far` alone.
(define (first [x : (& a i64)] [_y : (& b i64)]) : (& a i64)
  x)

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
    (deref (app first (& v)))))