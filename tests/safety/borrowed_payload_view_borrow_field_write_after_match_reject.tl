;; #10400: a match on the field in between leaves the borrow of the binding live:
;; writing the field still conflicts.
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
        [w (& p)]
        (begin
          (match p.n
            [0 1]
            [_ 0])
          (set! p.n 7)
          (read-pay w)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)