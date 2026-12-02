;; #10373: a match on a field of a payload matched through `&` leaves its other
;; fields borrowed content: moving one out afterwards is still E0208.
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

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (begin
        (match p.n
          [0 1]
          [_ 0])
        (let
          [y p.inner]
          (read-holder (& y))))]
    [(Slot.None) 0]))

(define (main) : i64
  0)