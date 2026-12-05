;; A by-value opaque parameter is reported at the written type (#8739).
(import opaque_dep)

(define (take [fd : i64] [c : opaque_dep.Connection]) : i64
  fd)

(define (main) : i64
  0)