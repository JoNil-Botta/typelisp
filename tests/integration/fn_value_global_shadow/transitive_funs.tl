(import shadow_globals)

(define (directory [x : i64]) : i64
  (+ x (- shadow_globals.directory 6)))

(define (call-it [f : (-> i64 i64)]) : i64
  (f 41))