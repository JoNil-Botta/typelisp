;; A `_` arm that can receive a variant with an owned payload leaves the
;; parameter obligated on that path (#6947).
(define (release [_n : i64]) : unit
  unit)

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(defenum Outcome
  (:cleanup close-outcome)
  (Success Owner (:owned))
  (Retry Owner (:owned))
  (Failure i64))

(define (take [r : Outcome]) : i64
  (match r
    [(Success v)
      (close-owner v)
      1]
    [_ 2]))

(define (main) : i64
  (take (Outcome.Failure 0)))