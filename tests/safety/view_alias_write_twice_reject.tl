;; #10309: a `&mut` payload bound by a match through `&mut` writes through the
;; matched path wherever it moves, so two aliases of one payload, each written
;; while the other is live, are two live writers.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (&mut r i64))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (match om.slot
        [(Slot.Some p2)
          (let
            [q p]
            [q2 p2]
            (set! (deref q) 1)
            (set! (deref q2) 2)
            (deref q))]
        [(Slot.None) 0])]
    [(Slot.None) 0]))

(define (main) : i64
  0)