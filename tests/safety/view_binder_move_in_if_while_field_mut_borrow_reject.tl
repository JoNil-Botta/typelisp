;; #10488: matched through `&mut`, moving the binding in an `if` branch while a
;; mutable borrow of its field is still used after the `if` moves a borrowed
;; place (Rust E0505).
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (inner (Holder r)))

(defenum Slot
  (:lifetimes r)
  (Some (Pay r))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [w (&mut p.n)]
        [c 1]
        (if (> c 0)
          (let
            [q p]
            (set! q.n 5)
            0)
          1)
        (set! (deref w) 1)
        0)]
    [(Slot.None) 0]))

(define (main) : i64
  0)