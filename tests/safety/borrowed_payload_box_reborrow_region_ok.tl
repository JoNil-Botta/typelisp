;; #10394: matched through `&mut r`, the reborrow lives for `r`.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Box (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [fallback : (&mut r i64)]) : (&mut r i64)
  (match om.slot
    [(Slot.Some p) (&mut (deref (deref p)))]
    [(Slot.None) fallback]))

(define (main) : i64
  0)