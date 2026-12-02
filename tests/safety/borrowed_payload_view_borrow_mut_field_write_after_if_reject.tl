;; #10400: an `if` through the mutable borrow of the binding in between leaves
;; it live: writing a field of the binding still conflicts.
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

(define (read-pay [q : (& (Pay r))]) : i64
  q.n)

(define (read-pay-mut [q : (&mut (Pay r))]) : i64
  q.n)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [v : (&mut r i64)]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [w (&mut p)]
        (begin
          (if (= (read-pay-mut w) 0)
            1
            2)
          (set! p.n 7)
          (read-pay-mut w)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)