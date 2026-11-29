;; Two incomparable lower bounds fit no candidate, in either order (#9087).
(defstruct RefBox
  (:lifetimes t)
  (value (& t i64)))

(defstruct Consumer
  (:lifetimes t)
  (apply (-> (& t i64) i64)))

(define (both [c1 : (Consumer t)] [c2 : (Consumer t)]) : i64
  0)

(define (probe [c1 : (Consumer a)] [c2 : (Consumer b)]) : i64
  (both c1 c2))

(define (main) : i64
  0)