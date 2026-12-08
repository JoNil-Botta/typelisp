;; Match arms returning functions with different result types do not join.
(defenum C
  (A)
  (B))

(define (a1 [x : i64]) : i64
  (+ x 1))

(define (a2 [x : i64]) : u64
  (cast x : u64))

(define (pick [c : C]) : (-> i64 i64)
  (match c
    [A a1]
    [B a2]))

(define (main) : i64
  ((pick A) 1))