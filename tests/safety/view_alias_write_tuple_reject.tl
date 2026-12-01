;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so building it into a
;; tuple takes a `&mut` out of the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (&mut r i64))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [t (tuple p 1)]
        (set! (deref (tuple-ref t 0)) 9)
        0)]
    [(Slot.None) 0]))

(define (main) : i64
  0)