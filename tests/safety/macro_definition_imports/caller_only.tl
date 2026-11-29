(import deps.values)
(import via_dep)

(define (main) : i64
  (+ (values.answer) (via_dep.answer)))