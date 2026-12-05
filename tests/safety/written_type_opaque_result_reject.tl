;; A by-value opaque result is reported at the written type (#8739).
(import opaque_dep)

(define (take [fd : i64]) : opaque_dep.Connection
  (opaque_dep.make fd))

(define (main) : i64
  0)