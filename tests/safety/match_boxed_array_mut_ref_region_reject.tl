(defenum Slot
  (:lifetimes r)
  (Items (Box (Array (&mut r (&mut r i64)) 1))))

(defstruct Holder
  (:lifetimes r)
  (slot (Slot r)))

(define (check-view [holder : (&mut s (Holder r))]) : unit
  (match holder.slot
    [(Slot.Items (box (array p)))
      (let
        [q : (&mut r (&mut r i64)) p]
        unit)]))

(define (main) : i64
  0)