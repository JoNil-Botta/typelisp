;; Copying one field leaves a loan of its sibling active.
(import stdlib.arena)

(defstruct Sub
  (n i64))

(defstruct Holder
  (:lifetimes r)
  (n i64)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (sub Sub)
  (link (Holder r)))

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
        [(Slot.Some (Pay sub holder))
          (set! holder.n sub.n)
          (&mut holder.n)]
        [_ (&mut (deref other))])]
    (let
      [q (&mut om.slot)]
      (set! (deref q) (Slot.None)))
    (deref hold)))

(define (main) : i64
  0)