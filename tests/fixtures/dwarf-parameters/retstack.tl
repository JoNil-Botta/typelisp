(import stdlib.io)

(define (pick
  [n : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64])
  (:cold) : i64
  (if (= n 0)
    (+ a (+ b (+ c (+ d (+ e f)))))
    (+ n (pick (- n 1) b c d e f n))))

(define (caller [x : i64])
  (:cold) : i64
  (+ (pick x x x x x x x) x))

(define (main) : i64
  (caller (io.arg-count)))