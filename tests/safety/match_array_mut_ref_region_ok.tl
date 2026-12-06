(defstruct Slots
  (:lifetimes r)
  (items (Array (&mut r (&mut r i64)) 1)))

(defenum Slot
  (:lifetimes r)
  (Direct (Array (&mut r (&mut r i64)) 1))
  (Nested (Array (Array (&mut r (&mut r i64)) 1) 1))
  (Pair (Tuple (Array (&mut r (&mut r i64)) 1) i64))
  (Record (Slots r)))

(defstruct Holder
  (:lifetimes r)
  (slot (Slot r)))

(define (check-view [holder : (&mut s (Holder r))]) : unit
  (match holder.slot
    [(Slot.Direct (array p))
      (let
        [q : (&mut s (&mut r i64)) p]
        unit)]
    [(Slot.Nested (array (array p)))
      (let
        [q : (&mut s (&mut r i64)) p]
        unit)]
    [(Slot.Pair (tuple (array p) _))
      (let
        [q : (&mut s (&mut r i64)) p]
        unit)]
    [(Slot.Record (fields [(array p) items]))
      (let
        [q : (&mut s (&mut r i64)) p]
        unit)]))

(define (check-owned [items : (Array (&mut r (&mut r i64)) 1)]) : unit
  (match items
    [(array p)
      (let
        [q : (&mut r (&mut r i64)) p]
        unit)]))

(define (main) : i64
  0)