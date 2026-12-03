;; #10506: after a reassignment, writing the binder through a call once its shared borrow is dead is accepted.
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

(define (write-pay-mut [q : (&mut (Pay r))]) : i64
  (begin
    (set! q.n 9)
    0))

(define (read-outer [s : (& (Outer r))]) : i64
  0)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [v : (&mut r i64)]
  [c : bool]) : i64
  (match om.slot
    [(Slot.None) 0]
    [(Slot.Some p)
      (begin
        (set! p (Pay 1 (Holder v)))
        (let
          [x (& p)]
          (begin
            (read-pay x)
            (write-pay-mut (&mut p)))))]))

(define (main) : i64
  0)