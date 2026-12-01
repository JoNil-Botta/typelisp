;; #10309: a cursor steps to the `&mut` payload of a match through `&mut` and
;; writes through it; the matched path is not used again.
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
  [om : (&mut r (Outer r))]
  [start : (in r (&mut r i64))]) : i64
  (let
    [cur : (in r (&mut r i64)) start]
    (set! (deref cur) 1)
    (match om.slot
      [(Slot.Some p) (set! cur p)]
      [(Slot.None) unit])
    (set! (deref cur) 42)
    0))

(define (main) : i64
  0)