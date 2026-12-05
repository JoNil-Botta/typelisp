(defstruct Holder
  (b (Box i64)))

(defenum Slot
  (:lifetimes a)
  (Some (& a Holder) (Box i64))
  (None))

(defstruct Keep
  (:lifetimes a)
  (h (& a Holder))
  (k (Box i64)))

(defstruct Outer
  (:lifetimes a)
  (slot (Slot a))
  (keep (Keep a)))

(define (shared [r : (& r (Outer h))]) : i64
  (match r.slot
    [(Slot.Some s _k) (deref s.b)]
    [(Slot.None) 0]))

(define (exclusive [r : (&mut r (Outer h))]) : i64
  (match r.slot
    [(Slot.Some s _k) (deref s.b)]
    [(Slot.None) 0]))

(define (bound [r : (& r (Outer h))]) : i64
  (let
    [slot r.slot]
    (match slot
      [(Slot.Some h _) (deref h.b)]
      [(Slot.None) 0])))

(define (field [r : (& r (Outer h))]) : i64
  (let
    [v r.keep]
    (deref v.k)))

(define (main) : i64
  (let
    [hh (Holder (box 11))]
    [o (Outer (Slot.Some (& hh) (box 1)) (Keep (& hh) (box 9)))]
    (+ (shared (& o)) (exclusive (&mut o)) (bound (& o)) (field (& o)))))