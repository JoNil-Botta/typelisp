;; A by-value opaque let annotation is reported at the written type (#8739).
(import opaque_dep)

(define (main) : i64
  (let
    [c : opaque_dep.Connection 0]
    0))