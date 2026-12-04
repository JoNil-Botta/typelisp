;; #10496: a `&mut` of a match binder's field stored, through a call, into the binder's own `r` field outlives the view: the view's loan reaches `om`'s `r`, so the next match of `om.slot` conflicts with it.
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

(define (pin [o : (&mut s (Outer r))]) : (&mut r (Outer r))
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of o) : (Ptr (&mut r (Outer r)))))))

;; Stores x into h.
(define (store [h : (&mut s (Holder r))] [x : (&mut r i64)]) : unit
  (set! h.ptr x))

;; Stores a `&mut` of the payload's `n` into the payload's own `inner.ptr`,
;; then keeps using `om` while that loan is live inside it.
(define (ex
  [_o : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [v : (&mut r i64)]) : i64
  (match om.slot
    [(Slot.Some p) (store (&mut p.inner) (&mut p.n))]
    [_ unit])
  ;; om.slot.Some.inner.ptr -> om.slot.Some.n. Read it back through a fresh match.
  (match om.slot
    [(Slot.Some q)
      (set! q.n 1000)
      (deref q.inner.ptr)]
    [_ 0]))

(define (exercise [a : (& (arena.Arena r))]) : i64
  (let
    [outer : (Outer r) (Outer (Slot.Some (Pay 40 (Holder (mk-cell a 5)))))]
    (ex a (pin (&mut outer)) (mk-cell a 6))))

(define (main) : i64
  (let
    [o (arena.make)]
    [result : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    (- result 1000)))