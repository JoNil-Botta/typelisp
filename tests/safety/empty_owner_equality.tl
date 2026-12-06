(defstruct Owner
  (:cleanup close-owner)
  (x unit))

(define (same? [a : (& Owner)] [b : (& Owner)]) : bool
  (= (deref a) (deref b)))

(define (main) : i64
  0)