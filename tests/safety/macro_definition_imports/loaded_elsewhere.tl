(import transitive)
(import via_dep)

(define (main) : i64
  (+ (transitive.answer) (via_dep.answer)))