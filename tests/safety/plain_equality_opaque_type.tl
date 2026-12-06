(import opaque_dep)

(define (same? [a : (& opaque_dep.State)] [b : (& opaque_dep.State)]) : bool
  (= (deref a) (deref b)))

(define (main) : i64
  0)