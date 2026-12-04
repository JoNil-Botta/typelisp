;; #10496: in a loop, borrowing the whole of `om` while the `&mut` of the binder's field is still live conflicts with it.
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
  [v : (&mut r i64)]) : i64
  (let
    [acc : i64 0]
    (while (< acc 3)
      (match om.slot
        [(Slot.Some p)
          (let
            [w (&mut p.n)]
            (set! acc (+ acc (read-outer (& (deref om)))))
            (set! (deref w) 1)
            (set! acc (+ acc 1)))]
        [_ (set! acc 9)]))
    acc))

(define (main) : i64
  0)