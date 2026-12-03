;; #10446: matched through `&mut`, reading through a reference field of the
;; binding after the last use of a mutable reborrow through it is accepted.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (inner (Holder r)))

(defenum Slot
  (:lifetimes r)
  (Some (Pay r))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [w (&mut p.inner.ptr)]
        (begin
          (set! (deref w) 1)
          (deref p.inner.ptr)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)