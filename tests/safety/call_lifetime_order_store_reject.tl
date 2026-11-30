;; Storing a shorter reference into a box pinned to the longer lifetime is rejected (#9087).
(defstruct RefBox
  (:lifetimes t)
  (value (& t i64)))

(defstruct Consumer
  (:lifetimes t)
  (apply (-> (& t i64) i64)))

(define (store [target : (&mut r (RefBox t))] [v : (& t i64)]) : unit
  (set! target.value v))

(define (probe [target : (&mut a (RefBox a))]) : i64
  (let
    [local : i64 7]
    (store target (& local))
    0))

(define (main) : i64
  0)