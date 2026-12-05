;; A macro argument the policy walk skips leaves the occurrences unnumbered, so
;; the by-value let is reported at its declaration, not the legal cast (#8739).
(import opaque_dep)

(defmacro (wrap [p : Expr]) : Expr
  `(let
    [q ,p]
    0))

(define (f [p : (Ptr opaque_dep.Connection)]) : i64
  (let
    [t
      (wrap
        (unsafe
          (ptr-cast p : (Ptr opaque_dep.Connection))))]
    [c : opaque_dep.Connection
      (unsafe
        (ptr-read p))]
    0))

(define (main) : i64
  0)