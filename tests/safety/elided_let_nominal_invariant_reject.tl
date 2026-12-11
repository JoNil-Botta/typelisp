;; #8853: invariant nominal lifetime mismatch renders elided lifetime without leaking internals.
(defstruct Cell
  (:lifetimes a b)
  (p (&mut a (& b i64))))

(define (bad [x : (&mut program (& i64))]) : (Cell program program)
  (let
    [c (Cell x)]
    c))

(define (main) : i64
  0)