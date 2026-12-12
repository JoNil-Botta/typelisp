(import stdlib.io)

(define visits : i64
  0)

(define (record-start) : i64
  (set! visits (+ visits 1))
  (io.arg-count))

(define seed : i64
  (record-start))

;; Both loop calls can use the packed clone. Only the callback needs the
;; original eight-argument entry.
(define (worker
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [g : i64]
  [n : i64]) : i64
  (let
    [sum (+ a b c d e f g)]
    (while (> n 0)
      (let
        [k : i64 n]
        (while (> k 0)
          (set! sum (+ (* 3 sum) k))
          (set! k (- k 1))))
      (set! n (- n 1)))
    sum))

(define (run [s : i64]) : i64
  (let
    [i : i64 0]
    [sum : i64 0]
    (while (< i (+ s 1))
      (set!
        sum
        (+ sum (worker s (+ s 1) (+ s 2) (+ s 3) (+ s 4) (+ s 5) (+ s 6) i)))
      (set!
        sum
        (+
          sum
          (worker s (+ s 1) (+ s 2) (+ s 3) (+ s 4) (+ s 5) (+ s 6) (- 1 i))))
      (set! i (+ i 1)))
    sum))

;; No TypeLisp call names this C entry.
(define (exported [x : i64])
  (:export-symbol "tl_reach_export") : i64
  (+ x seed))

(cfg
  (not direct-only)
  (define (apply-worker [callback : (-> i64 i64 i64 i64 i64 i64 i64 i64 i64)])
    (:cold) : i64
    (callback 1 2 3 4 5 6 7 0)))

(define (main) : i64
  ;; With one argv entry the loop calls each of worker(0) = 28 and
  ;; worker(1) = 85 twice.
  (if (and
    (= visits 1)
    (= (run seed) 226)
    (cfg (not direct-only) (= (apply-worker worker) 28) true))
    42
    1))