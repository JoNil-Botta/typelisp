;; #10446: a binder of a two-field payload matched through `&mut`: reading
;; its field while a mutable borrow of that field is live reads a mutably borrowed
;; place.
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
        [k p.n]
        (set! (deref w) m)
        k)]
    [(Two.Nope) 0]))

(define (main) : i64
  0)