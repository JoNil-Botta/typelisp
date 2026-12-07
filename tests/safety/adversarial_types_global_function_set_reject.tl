;; `set!` of a function global rejects a function over another integer type.
(define (inc [a : i64]) : i64
  (+ a 1))

(define (inc32 [a : i32]) : i32
  (+ a 1))

(define g : (-> i64 i64)
  inc)

(define (main) : i64
  (begin
    (set! g inc32)
    (g 1)))