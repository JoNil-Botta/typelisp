;; Distinct invariant occurrences must agree exactly (#9087).
(defstruct RefBox
  (:lifetimes t)
  (value (& t i64)))

(defstruct Consumer
  (:lifetimes t)
  (apply (-> (& t i64) i64)))

(define (two [x : (&mut r (RefBox t))] [y : (&mut s (RefBox t))]) : i64
  0)

(define (probe [x : (&mut a (RefBox a))]) : i64
  (let
    [local : i64 7]
    [box : (RefBox local) (RefBox (& local))]
    (two x (&mut box))))

(define (main) : i64
  0)