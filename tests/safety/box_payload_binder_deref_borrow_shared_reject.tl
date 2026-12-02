;; #10362: twin of box_payload_binder_deref_borrow. Matched through `&`, the
;; `&mut` behind the Box payload is reached through a shared reference, so a
;; mutable borrow of its referent is rejected (E0207), not unimplemented.
(import stdlib.arena)

(defenum SlotB
  (:lifetimes r)
  (Some (Box (&mut r i64)))
  (None))

(defstruct OB
  (:lifetimes r)
  (slot (SlotB r)))

(define (exercise [_o : (& (arena.Arena r))] [om : (& r (OB r))]) : unit
  (match om.slot
    [(SlotB.Some p)
      (let
        [y (&mut (deref (deref p)))]
        (set! (deref y) 9))]
    [(SlotB.None) unit]))

(define (main) : i64
  0)