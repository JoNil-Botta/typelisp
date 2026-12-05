;; The by-value parameter, not the pointer referent before it, is reported (#8739).
(import opaque_dep)

(define (take [p : (Ptr opaque_dep.Connection)] [c : opaque_dep.Connection]) : i64
  0)

(define (main) : i64
  0)