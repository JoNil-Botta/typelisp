;; #10394: a reborrow of the `&mut` field of a boxed struct payload matched
;; through `&mut s` lives only for `s`.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Box (Holder r)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut s (Outer r))]
  [fallback : (&mut r i64)]) : (&mut r i64)
  (match om.slot
    [(Slot.Some p) (&mut (deref (deref p).ptr))]
    [(Slot.None) fallback]))

(define (main) : i64
  0)