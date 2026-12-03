;; A `_` arm receives only variants no earlier arm takes whole; when each of
;; those has an empty cleanup plan, it owes nothing, for a by-value parameter
;; and a let owner alike (#6947).
(define cleaned : i64
  0)

(define (release [n : i64]) : unit
  (set! cleaned (+ cleaned n)))

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(defenum Outcome
  (:cleanup close-outcome)
  (Success Owner (:owned))
  (Failure i64)
  (Pending))

(define (take [r : Outcome]) : i64
  (match r
    [(Success v)
      (close-owner v)
      1]
    [_ 2]))

(define (local [r : Outcome]) : i64
  (let
    [held : Outcome r]
    (match held
      [(Success v)
        (close-owner v)
        10]
      [_ 20])))

(define (main) : i64
  (+
    (take (Outcome.Success (Owner 7)))
    (take (Outcome.Failure 3))
    (local (Outcome.Success (Owner 30)))
    (local Outcome.Pending)
    cleaned))