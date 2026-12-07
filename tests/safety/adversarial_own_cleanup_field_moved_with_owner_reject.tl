;; Moving an owned field out of a with-bound owner is rejected.
(define (close-fd [fd : i64]) : unit
  unit)

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(defstruct Two
  (:cleanup close-two)
  (a Handle (:owned))
  (b Handle (:owned)))

(define (keep [h : Handle]) : unit
  (close-handle h))

(define (main) : i64
  (with ([t (Two (Handle 1) (Handle 2)) close-two]) (keep t.a) 0))