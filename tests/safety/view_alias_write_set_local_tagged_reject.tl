;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so assigning it to a
;; local that is then moved out and written is a write through the shared
;; reference.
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
  (let
    [y : (in r (&mut r i64)) x]
    (match om.slot
      [(Slot.Some p) (set! y p)]
      [(Slot.None) unit])
    (let
      [z y]
      (set! (deref z) 9)
      0)))

(define (main) : i64
  0)