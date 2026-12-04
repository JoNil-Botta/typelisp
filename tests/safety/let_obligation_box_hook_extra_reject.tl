;; A hook that forwards to the element's cleanup but also does anything else
;; must still run: moving the owner out of its `(Box Owner)` field leaves the
;; struct only partly discharged (#6947).
(define hooked : i64
  0)

(define (release [_n : i64]) : unit
  unit)

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(define (custom [o : (Box Owner)]) : unit
  (set! hooked 100)
  (close-owner (deref o)))

(defstruct Wrap
  (:cleanup close-wrap)
  (a (Box Owner) (:cleanup custom)))

(define (main) : i64
  (let
    [w : Wrap (Wrap (box (Owner 1)))]
    (close-owner (deref w.a)))
  hooked)