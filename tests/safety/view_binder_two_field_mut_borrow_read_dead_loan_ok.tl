;; #10446: a binder of a two-field payload matched through `&mut`: reading
;; its field after the last use of a mutable borrow of that field is accepted.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (inner (Holder r)))

(defenum Two
  (:lifetimes r)
  (Both (Pay r) i64)
  (Nope))

(defstruct TOuter
  (:lifetimes r)
  (t (Two r)))

(define (exercise [_owner : (& (arena.Arena r))] [ot : (&mut r (TOuter r))]) : i64
  (match ot.t
    [(Two.Both p m)
      (let
        [w (&mut p.n)]
        (begin
          (set! (deref w) m)
          p.n))]
    [(Two.Nope) 0]))

(define (main) : i64
  0)