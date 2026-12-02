;; #10362: a `(Box (&mut r i64))` payload binder matched through `&mut` can be
;; dereferenced twice and borrowed: only the Box's contents are borrowed, so
;; the Box place holding a reference is no reference-containing borrow.
(import stdlib.arena)

(defenum SlotB
  (:lifetimes r)
  (Some (Box (&mut r i64)))
  (None))

(defstruct OB
  (:lifetimes r)
  (slot (SlotB r)))

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (&mut r i64)
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

;; `unsafe` only gives the holder's borrow the arena's lifetime.
(define (pin [o : (&mut s (OB r))]) : (&mut r (OB r))
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of o) : (Ptr (&mut r (OB r)))))))

(define (bump [_owner : (& (arena.Arena r))] [om : (&mut r (OB r))]) : i64
  (match om.slot
    [(SlotB.Some p)
      (let
        [y (&mut (deref (deref p)))]
        (set! (deref y) (+ (deref y) 30))
        (let
          [z (& (deref (deref p)))]
          (deref z)))]
    [(SlotB.None) 0]))

(define (exercise [a : (& (arena.Arena r))]) : i64
  (let
    [outer : (OB r) (OB (SlotB.Some (in-arena a (box (mk-cell a 12)))))]
    [om (pin (&mut outer))]
    (bump a om)))

(define (main) : i64
  (let
    [o (arena.make)]
    [result : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    result))