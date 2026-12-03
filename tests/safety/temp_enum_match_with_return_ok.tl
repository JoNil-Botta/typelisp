;; A temporary's owned payload moved into a `with` binding is cleaned exactly
;; once on the early return (#10499).
(define cleaned : i64
  0)

(define (release [n : i64]) : unit
  (set! cleaned (+ cleaned n)))

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(defenum Outcome
  (:cleanup close-outcome)
  (Success Owner (:owned)))

(define (make) : Outcome
  (Success (Owner 1)))

(define (cancel) : i64
  (match (make)
    [(Success value) (with ([live value close-owner]) (return 42))]))

(define (main) : i64
  (cancel)
  cleaned)