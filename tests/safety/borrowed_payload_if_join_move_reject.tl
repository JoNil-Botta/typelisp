;; #10373: an `if` join of a struct field of a payload matched through `&`
;; moves it out of the shared reference (E0208, not an unsupported projection).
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
      (let
        [y
          (if (= p.n 0)
            p.inner
            (begin
              unit
              p.inner))]
        (read-holder (& y)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)