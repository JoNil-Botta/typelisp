(defmacro (make-ops) : Module
  `(begin
    (module generated.ops)
    (define (step [x : i64]) : i64
      (+ x 1))
    (define callback : (-> i64 i64)
      step)
    (define (invoke [f : (-> i64 i64)]) : i64
      (f 41))))