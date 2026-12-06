(defstruct Owner
  (:cleanup close-owner)
  (n i64))

(define (same? [a : (& (Tuple Owner i64))] [b : (& (Tuple Owner i64))]) : bool
  (= (deref a) (deref b)))

(define (main) : i64
  0)