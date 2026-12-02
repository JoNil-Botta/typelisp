;; #10400: matched through `&mut`, assigning the binding while a borrow of its
;; field is live writes a borrowed place.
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

(define (read-holder [h : (& (Holder r))]) : i64
  (deref h.ptr))

(define (read-pay [q : (& (Pay r))]) : i64
  q.n)

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [v : (&mut r i64)]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [h (& p.inner)]
        (begin
          (set! p (Pay 1 (Holder v)))
          (read-holder h)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)