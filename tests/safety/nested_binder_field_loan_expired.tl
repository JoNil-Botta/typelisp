;; A loan of the nested field ends before the variant is reborrowed.
(import stdlib.arena)

(defstruct Sub
  (:lifetimes r)
  (n i64)
  (other (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (sub (Sub r))
  (link (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Pay r))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (ex [a : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (let
    [other (in-arena a (box (cast 7 : i64)))]
    [hold
      (match om.slot
        [(Slot.Some (Pay sub _)) (&mut sub.n)]
        [_ (&mut (deref other))])]
    [n (deref hold)]
    (let
      [q (&mut om.slot)]
      (set! (deref q) (Slot.None)))
    n))

(define (main) : i64
  0)