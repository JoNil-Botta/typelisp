;; #10400: a binder of a two-field variant, reassigned on one path, may still view `om`'s payload.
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
  [om : (&mut r (TOuter r))]
  [v : (&mut r i64)]
  [c : bool]) : i64
  (match om.t
    [(Two.Nope) 0]
    [(Two.Both p k)
      (begin
        (if c
          (set! p (Pay 1 (Holder v)))
          unit)
        (let
          [s (& (deref om))]
          (begin
            (set! p.n 3)
            (read-touter s))))]))

(define (main) : i64
  0)