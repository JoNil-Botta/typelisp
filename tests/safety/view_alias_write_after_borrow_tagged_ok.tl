;; #10309: an alias of a `&mut` payload bound by a match through `&mut` is
;; written once the borrow of its referent has ended.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [y p]
        [v (& (deref y))]
        [n : i64 (deref v)]
        (set! (deref y) (+ n 2))
        n)]
    [(Slot.None) 0]))

(define (main) : i64
  0)