;; A consumer requiring the longer lifetime cannot take the shorter pinned referent (#9087).
(defstruct RefBox
  (:lifetimes t)
  (value (& t i64)))

(defstruct Consumer
  (:lifetimes t)
  (apply (-> (& t i64) i64)))

(define (take [consumer : (Consumer t)] [target : (&mut r (RefBox t))]) : i64
  (consumer.apply target.value))

(define (probe [consumer : (Consumer a)]) : i64
  (let
    [local : i64 7]
    [box : (RefBox local) (RefBox (& local))]
    (take consumer (&mut box))))

(define (main) : i64
  0)