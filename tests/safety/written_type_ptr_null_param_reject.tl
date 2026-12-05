;; A ptr-null type the policy walk skips leaves the occurrences unnumbered, so
;; the by-value let is reported at its declaration, not the legal referent
;; (#8739).
(import opaque_dep)

(define (f [p : (Ptr opaque_dep.Connection)]) : i64
  (let
    [n (ptr-null : (Ptr opaque_dep.Connection))]
    [c : opaque_dep.Connection
      (unsafe
        (ptr-read p))]
    0))

(define (main) : i64
  0)