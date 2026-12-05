;; A ptr-null type the policy walk skips leaves the occurrences unnumbered, so
;; the unknown let type is reported at its declaration (#8739).
(define (f [a : (Ptr i64)]) : i64
  (let
    [n : (Ptr i64) (ptr-null : (Ptr Nope))]
    [c : Nope 0]
    0))

(define (main) : i64
  0)