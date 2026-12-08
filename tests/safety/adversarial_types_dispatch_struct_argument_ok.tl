;; A defdispatch over a by-value struct argument reads every field in the selected body.
(defstruct S
  (a i64)
  (b i64)
  (c i64))

(define (fs [x : S]) : i64
  (+ x.a (+ x.b x.c)))

(define (fa [x : S]) : i64
  (+ x.c (+ x.b x.a)))

(defdispatch f (scalar fs) (avx2 fa))

(define (main) : i64
  (f (S 2 3 5)))