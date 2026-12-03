;; A hook that only forwards to the element's declared cleanup counts as
;; owned: moving the owner out of its `(Box Owner)` field and cleaning it
;; discharges the struct, and the cleanup runs exactly once (#6947).
(define cleaned : i64
  0)

(define (release [n : i64]) : unit
  (set! cleaned (+ cleaned n)))

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(define (close-owner-boxed [o : (Box Owner)]) : unit
  (close-owner (deref o)))

(defstruct Wrap
  (:cleanup close-wrap)
  (a (Box Owner) (:cleanup close-owner-boxed)))

(define (main) : i64
  (let
    [w : Wrap (Wrap (box (Owner 42)))]
    (close-owner (deref w.a)))
  cleaned)