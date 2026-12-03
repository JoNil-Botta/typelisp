;; #10447: returning `(& p)` at the view region from a match through `(& r (Outer r))` is accepted.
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

(define (get
  [_owner : (& (arena.Arena r))]
  [o : (& r (Outer r))]
  [d : (& r (Pay r))]) : (& r (Pay r))
  (match o.slot
    [(Slot.None) d]
    [(Slot.Some p) (& p)]))

(define (main) : i64
  0)