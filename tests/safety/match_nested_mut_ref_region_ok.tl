(defstruct Entry
  (:lifetimes r)
  (ptr (&mut r (&mut r i64))))

(defenum Slot
  (:lifetimes r)
  (Some (&mut r (&mut r i64)))
  (Pair (Tuple (&mut r (&mut r i64)) i64))
  (Record (Entry r))
  (Boxed (Box (&mut r (&mut r i64))))
  (Entries (Array (Entry r) 1))
  (None))

(defstruct Holder
  (:lifetimes r)
  (slot (Slot r)))

(define (select-slot
  [holder : (&mut s (Holder r))]
  [fallback : (&mut s (&mut r i64))]) : (&mut s (&mut r i64))
  (match holder.slot
    [(Slot.Some p) p]
    [(Slot.Pair (tuple p _)) p]
    [(Slot.Record (fields [p ptr])) p]
    [(Slot.Boxed (box p)) p]
    [(Slot.Entries (array (Entry p))) p]
    [(Slot.None) fallback]))

(define (main) : i64
  0)