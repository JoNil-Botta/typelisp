;; A temporary has no later use, so an arm whose variant has nothing to clean
;; discharges it even when no arm moves a payload out; the arm receiving an
;; owned payload never returns.
(import stdlib.io)

(define cleaned : i64
  0)

(define (release [n : i64]) : unit
  (set! cleaned (+ cleaned n)))

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(defenum Outcome
  (:cleanup close-outcome)
  (Live Owner (:owned))
  (Failed i64))

(define (make) : Outcome
  (Failed 41))

(define (main) : i64
  (match (make)
    [(Failed 41) (+ cleaned 41)]
    [_ (io.panic "unexpected live owner")]))