;; Names the runtime prelude also defines, with other kinds and types.
(define (inc [x : i64]) : i64
  (+ x 1))

(define os-write : (-> i64 i64)
  inc)

(define (ptr-arg [x : i64]) : i64
  (+ x 41))

(define (call-it [f : (-> i64 i64)]) : i64
  (f 41))