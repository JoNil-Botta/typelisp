;; The by-value field, not the pointer referent field before it, is reported
;; (#8739).
(import opaque_dep)

(defstruct Holder
  (p (Ptr opaque_dep.Connection))
  (c opaque_dep.Connection))

(define (main) : i64
  0)