;; #10394: matched through `&mut r`, the field reborrow lives for `r`.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Holder r))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [fallback : (&mut r i64)]) : (&mut r i64)
  (match om.slot
    [(Slot.Some p) (&mut (deref p.ptr))]
    [(Slot.None) fallback]))

(define (main) : i64
  0)