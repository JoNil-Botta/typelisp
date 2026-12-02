;; #10373: matched through `&mut`, writing through the field's `&mut` in a match
;; on another field stays accepted.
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

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (match p.n
        [0
          (begin
            (set! (deref p.inner.ptr) 5)
            0)]
        [_ (read-holder (& p.inner))])]
    [(Slot.None) 0]))

(define (main) : i64
  0)