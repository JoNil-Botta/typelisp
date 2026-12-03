;; A field hook must still run whatever its type unless it is exactly one
;; forwarding call: a hook that binds the element first is not one, so moving
;; the owner out of its `(Box Owner)` field leaves the struct only partly
;; discharged (#6947).
(define (release [_n : i64]) : unit
  unit)

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(define (custom [o : (Box Owner)]) : unit
  (let
    [inner : Owner (deref o)]
    (close-owner inner)))

(defstruct Wrap
  (:cleanup close-wrap)
  (a (Box Owner) (:cleanup custom)))

(define (main) : i64
  (let
    [w : Wrap (Wrap (box (Owner 1)))]
    (close-owner (deref w.a)))
  0)