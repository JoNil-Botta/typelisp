;; #10447: writing the viewed slot after storing `(& p)` into a parameter's `r` field is E0207.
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

(defstruct Wrap
  (:lifetimes a r)
  (q (& a (Pay r))))

(defstruct WrapM
  (:lifetimes a r)
  (q (&mut a (Pay r))))

(define (read-pay [q : (& (Pay r))]) : i64
  q.n)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [out : (&mut (Wrap r r))]) : i64
  (begin
    (match om.slot
      [(Slot.None) 0]
      [(Slot.Some p)
        (begin
          (set! out.q (& p))
          0)])
    (set! om.slot (Slot.None))
    (read-pay out.q)))

(define (main) : i64
  0)