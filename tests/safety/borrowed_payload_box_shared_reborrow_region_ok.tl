;; #10394: matched through `& r`, the shared reborrow lives for `r`.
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
  [om : (& r (Outer r))]
  [fallback : (& r i64)]) : (& r i64)
  (match om.slot
    [(Slot.Some p) (& (deref (deref p)))]
    [(Slot.None) fallback]))

(define (main) : i64
  0)