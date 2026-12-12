(import decoy)

(define (step [x : i64]) : i64
  (+ x decoy.step))

(define (apply-step [f : (-> i64 i64)]) : i64
  (f 35))