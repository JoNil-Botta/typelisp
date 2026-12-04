;; #10496: once a match through `&mut` and its binder are dead, the matched place can be matched and written again and mutably borrowed.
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
    (match om.slot
      [(Slot.Some p) (set! p.n 4)]
      [_ unit])
    (match om.slot
      [(Slot.Some p)
        (set! acc p.n)
        (set! p.n (+ p.n 1))]
      [_ unit])
    (let
      [q (&mut om.slot)]
      (set! (deref q) (Slot.None)))
    acc))

(define (exercise [a : (& (arena.Arena r))]) : i64
  (let
    [outer : (Outer r) (Outer (Slot.Some (Pay 40 (Holder (mk-cell a 5)))))]
    [got : i64 (ex a (pin (&mut outer)) (mk-cell a 6))]
    (+ (* 10 got) (getn a (pin (&mut outer))))))

(define (main) : i64
  (let
    [o (arena.make)]
    [result : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    result))