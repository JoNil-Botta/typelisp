;; #10496: the self-pointer stored through a match binder keeps `om.slot` borrowed, so it cannot be pulled out and the variant switched under it.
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
  (Ref (&mut r i64))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (&mut r i64)
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (mk-outer [a : (& (arena.Arena r))]) : (&mut r (Outer r))
  (let
    [b (in-arena a (box (Outer (Slot.Some (Pay 40 (Holder (mk-cell a 5)))))))]
    (&mut (deref b))))

(define (store [h : (&mut s (Holder r))] [x : (&mut r i64)]) : unit
  (set! h.ptr x))

(define (ex
  [_o : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [v : (&mut r i64)]
  [w : (&mut r i64)]
  [u : (&mut r i64)]) : i64
  ;; om.slot.Some.inner.ptr := &mut om.slot.Some.n
  (match om.slot
    [(Slot.Some p) (store (&mut p.inner) (&mut p.n))]
    [_ unit])
  ;; Pull the self-pointer out by swapping the payload's Holder for one of v.
  (let
    [got : (Holder r)
      (match om.slot
        [(Slot.Some p) (replace! p.inner (Holder v))]
        [_ (Holder u)])]
    ;; got.ptr -> om.slot.Some.n. Switch the variant under it.
    (set! om.slot (Slot.Ref w))
    ;; Overwrite the Ref payload's pointer with an integer.
    (set! (deref got.ptr) 4242)
    (match om.slot
      [(Slot.Ref x) (deref x)]
      [_ 7])))

(define (exercise [a : (& (arena.Arena r))]) : i64
  (ex a (mk-outer a) (mk-cell a 6) (mk-cell a 9) (mk-cell a 11)))

(define (main) : i64
  (let
    [o (arena.make)]
    [result : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    result))