;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so a write through a
;; typed `let` alias of it is a write through the shared reference.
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
        [q : (in r (&mut r i64)) p]
        (set! (deref q) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)