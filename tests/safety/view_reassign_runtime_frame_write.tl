;; #10400: after the reassignment the field write goes to the binder's own value: `om`'s payload keeps 40.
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

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (&mut r i64)
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (pin [o : (&mut s (Outer r))]) : (&mut r (Outer r))
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of o) : (Ptr (&mut r (Outer r)))))))

(define (ex
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [v : (&mut r i64)]
  [c : bool]) : i64
  (match om.slot
    [(Slot.None) 0]
    [(Slot.Some p)
      (begin
        (if c
          (set! p (Pay 1 (Holder v)))
          unit)
        (set! p.n 3)
        0)]))

(define (getn [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.None) 100]
    [(Slot.Some q) q.n]))

(define (exercise [a : (& (arena.Arena r))]) : i64
  (let
    [outer : (Outer r) (Outer (Slot.Some (Pay 40 (Holder (mk-cell a 5)))))]
    (begin
      (ex a (pin (&mut outer)) (mk-cell a 6) true)
      (getn a (pin (&mut outer))))))

(define (main) : i64
  (let
    [o (arena.make)]
    [result : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    result))