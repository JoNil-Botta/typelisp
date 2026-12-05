;; A ptr-null type the policy walk skips leaves the occurrences unnumbered, so
;; the by-value let is reported at its declaration, not the legal annotation
;; (#8739).
(import opaque_dep)

(define (f) : i64
  (let
    [n : (Ptr opaque_dep.Connection) (ptr-null : (Ptr opaque_dep.Connection))]
    [c : opaque_dep.Connection
      (unsafe
        (ptr-read n))]
    0))

(define (main) : i64
  0)