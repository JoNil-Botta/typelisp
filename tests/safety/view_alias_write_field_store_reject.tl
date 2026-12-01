;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so storing it in a field
;; that is then written is a write through the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (&mut r i64))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (& r (Outer r))]
  [x : (&mut r i64)]) : i64
  (let
    [h (Holder x)]
    (match om.slot
      [(Slot.Some p) (set! h.ptr p)]
      [(Slot.None) unit])
    (set! (deref h.ptr) 9)
    0))

(define (main) : i64
  0)