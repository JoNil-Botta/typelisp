;; #10496: after a conditional reassignment the binder may still view its referent, so a `&mut` of the whole binder reborrows through the view: reading `om` while it lives conflicts.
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

(define (read-outer [s : (& (Outer r))]) : i64
  0)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (&mut r i64)
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (pin [o : (&mut s (Outer r))]) : (&mut r (Outer r))
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of o) : (Ptr (&mut r (Outer r)))))))

(define (getn [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.None) 100]
    [(Slot.Some q) q.n]))

(define (ex
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [v : (&mut r i64)]
  [c : bool]) : i64
  (match om.slot
    [(Slot.None) 0]
    [(Slot.Some p)
      (if c
        (set! p (Pay 1 (Holder v)))
        unit)
      (let
        [w (&mut p)]
        (read-outer (& (deref om)))
        (set! (deref w).n 1)
        0)]))

(define (main) : i64
  0)