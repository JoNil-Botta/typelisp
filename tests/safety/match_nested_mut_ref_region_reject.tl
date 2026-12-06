(defenum Slot
  (:lifetimes r)
  (Some (&mut r (&mut r i64)))
  (None))

(defstruct Holder
  (:lifetimes r)
  (slot (Slot r)))

(define (select-slot
  [holder : (&mut s (Holder r))]
  [fallback : (&mut r (&mut r i64))]) : (&mut r (&mut r i64))
  (match holder.slot
    [(Slot.Some p) p]
    [(Slot.None) fallback]))

(define (main) : i64
  0)