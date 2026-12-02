;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so assigning it to a
;; parameter that is then written is a write through the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (& r (Outer r))]
  [x : (in r (&mut r i64))]) : i64
  (match om.slot
    [(Slot.Some p) (set! x p)]
    [(Slot.None) unit])
  (set! (deref x) 9)
  0)

(define (main) : i64
  0)