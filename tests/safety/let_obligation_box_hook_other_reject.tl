;; A hook whose one call is not, by symbol identity, the element's declared
;; cleanup is not a forwarder, even when the callee has the same signature:
;; moving the owner out of its `(Box Owner)` field leaves the struct only
;; partly discharged (#6947).
(define (release [_n : i64]) : unit
  unit)

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(define (close-owner-logged [o : Owner]) : unit
  (close-owner o))

(define (custom [o : (Box Owner)]) : unit
  (close-owner-logged (deref o)))

(defstruct Wrap
  (:cleanup close-wrap)
  (a (Box Owner) (:cleanup custom)))

(define (main) : i64
  (let
    [w : Wrap (Wrap (box (Owner 1)))]
    (close-owner (deref w.a)))
  0)