;; #10400: in a loop body that reassigns first, the binder is its own: a write to its field conflicts with a live borrow of it.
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

(defenum Two
  (:lifetimes r)
  (Both (Pay r) i64)
  (Nope))

(defstruct TOuter
  (:lifetimes r)
  (t (Two r)))

(defstruct Wrap
  (:lifetimes a r)
  (q (& a (Pay r))))

(define (read-pay [q : (& (Pay r))]) : i64
  q.n)

(define (read-pay-mut [q : (&mut (Pay r))]) : i64
  q.n)

(define (read-outer [s : (& (Outer r))]) : i64
  0)

(define (read-touter [s : (& (TOuter r))]) : i64
  0)

(define (id [q : (& a (Pay r))]) : (& a (Pay r))
  q)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [v : (&mut r i64)]
  [c : bool]) : i64
  (match om.slot
    [(Slot.None) 0]
    [(Slot.Some p)
      (let
        [i 0]
        (begin
          (while (< i 2)
            (begin
              (set! p (Pay 1 (Holder v)))
              (let
                [w (& p)]
                (begin
                  (set! p.n 7)
                  (read-pay w)))
              (set! i (+ i 1))))
          0))]))

(define (main) : i64
  0)