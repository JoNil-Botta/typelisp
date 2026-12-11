;; #8750: E0207 rejects mutating a global while a closure capturing a let-bound borrow is live.
(defstruct Pay
  (a i64))

(define g : Pay
  (Pay 1))

(define (main) : i64
  (let
    [r (& g)]
    [f
      (lambda () : i64
        r.a)]
    (set! g (Pay 2))
    (f)))