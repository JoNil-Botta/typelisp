;; A hook whose body is a macro expansion never counts as forwarding: moving
;; the owner out of its field leaves the struct only partly discharged (#6947).
(define cleaned : i64
  0)

(define (release [n : i64]) : unit
  (set! cleaned (+ cleaned n)))

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(defmacro (fw [o : Expr]) : Expr
  `(close-owner ,o))

(define (fwd [p : (Box Owner)]) : unit
  (fw (deref p)))

(defstruct Wrap
  (:cleanup close-wrap)
  (a (Box Owner) (:cleanup fwd)))

(define (main) : i64
  (let
    [w : Wrap (Wrap (box (Owner 1)))]
    (close-owner (deref w.a)))
  cleaned)