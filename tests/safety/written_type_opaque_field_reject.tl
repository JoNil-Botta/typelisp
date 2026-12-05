;; A by-value opaque field is reported at the written type (#8739).
(import opaque_dep)

(defstruct Wrapper
  (count i64)
  (inner opaque_dep.Connection))

(define (main) : i64
  0)