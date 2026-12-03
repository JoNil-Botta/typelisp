;; A payload hook that does more than forward to the element's cleanup must
;; still run: an arm that moves the owner out of its `(Box Owner)` payload
;; does not take the shell over (#6947).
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

(defenum Slot
  (:cleanup close-slot)
  (Held (Box Owner) (:cleanup custom))
  (Empty))

(define (main) : i64
  (let
    [slot : Slot (Slot.Held (box (Owner 1)))]
    (match slot
      [(Held o) (close-owner (deref o))]
      [(Empty) unit]))
  0)