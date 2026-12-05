;; The by-value result, not the pointer referent parameter, is reported (#8739).
(import opaque_dep)

(define (take [p : (Ptr opaque_dep.Connection)]) : opaque_dep.Connection
  (unsafe
    (ptr-read p)))

(define (main) : i64
  0)