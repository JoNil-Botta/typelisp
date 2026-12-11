;; #8750: E0222 still rejects calling a global-mutating function while let-bound (& g) is live.
(defstruct Pay
  (a i64))

(define g : Pay
  (Pay 1))

(define (clobber!) : unit
  (set! g (Pay 2)))

(define (main) : i64
  (let
    [r (& g)]
    (clobber!)
    r.a))