;; A named binder of a temporary's owned payload owns it as a `let` does: an
;; early return that leaves it uncleaned is rejected (#10499).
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
    [(Success value) (return 42)]))

(define (main) : i64
  (cancel)
  cleaned)