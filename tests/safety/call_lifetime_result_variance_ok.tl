(defstruct Consumer
  (:lifetimes t)
  (apply (-> (& t i64) i64)))

(define (choose [x : (& t i64)] [_consumer : (Consumer t)]) : (& t i64)
  x)

(define (choose-swapped [_consumer : (Consumer t)] [x : (& t i64)]) : (& t i64)
  x)

(define (choose-consumer [_x : (& t i64)] [consumer : (Consumer t)]) : (Consumer
    t)
  consumer)

(define (probe [x : (& a i64)] [swapped? : bool]) : (& a i64)
  (let
    [local : i64 7]
    [callback : (-> (& local i64) i64)
      (lambda ([v : (& local i64)]) : i64
        (deref v))]
    [consumer : (Consumer local) (Consumer callback)]
    (if swapped?
      (choose-swapped consumer x)
      (choose x consumer))))

(define (probe-consumer [x : (& a i64)]) : i64
  (let
    [local : i64 7]
    [callback : (-> (& local i64) i64)
      (lambda ([v : (& local i64)]) : i64
        (deref v))]
    [consumer : (Consumer local) (Consumer callback)]
    [chosen : (Consumer local) (choose-consumer x consumer)]
    (chosen.apply (& local))))

(define (main) : i64
  (let
    [left : i64 17]
    [right : i64 25]
    (if (= (probe-consumer (& left)) 7)
      (+ (deref (probe (& left) false)) (deref (probe (& right) true)))
      1)))