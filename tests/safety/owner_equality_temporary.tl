(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:opaque)))

(define (main) : i64
  (if (= (Owner 1) (Owner 1))
    1
    0))