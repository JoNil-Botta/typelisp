;; #8750 soundness guard (a): a borrow of a mutable global cannot coerce to `program`.
(defstruct Pay
  (a i64))

(define g : Pay
  (Pay 1))

(define (main) : i64
  (let
    [r : (& program Pay) (& g)]
    (set! g (Pay 2))
    r.a))