;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so a mutable reborrow of
;; an alias of it is a mutable borrow through the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : unit
  (match om.slot
    [(Slot.Some p)
      (let
        [q p]
        [m (&mut (deref q))]
        (set! (deref m) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)