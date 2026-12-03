;; #10447: storing `(&mut p)` of a view into two parameters' `r` fields is E0207.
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
  [out : (&mut (WrapM r r))]
  [out2 : (&mut (WrapM r r))]) : i64
  (match om.slot
    [(Slot.None) 0]
    [(Slot.Some p)
      (begin
        (set! out.q (&mut p))
        (set! out2.q (&mut p))
        0)]))

(define (main) : i64
  0)