;; The by-value let annotation, not the pointer referent parameter, is reported
;; (#8739).
(import opaque_dep)

(define (take [p : (Ptr opaque_dep.Connection)]) : i64
  (let
    [c : opaque_dep.Connection
      (unsafe
        (ptr-read p))]
    0))

(define (main) : i64
  0)