;; #10400: a match on another field in between leaves the borrow of the field
;; live: assigning the binding still conflicts.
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
          (match p.n
            [0 1]
            [_ 0])
          (set! p (Pay 1 (Holder v)))
          (read-holder h)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)