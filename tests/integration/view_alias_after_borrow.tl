;; #10309: an alias of a `&mut` payload bound by a match through `&mut` is
;; written once the borrow of its referent has ended.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (&mut r i64))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (&mut r i64)
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

;; `unsafe` only gives the holder's borrow the arena's lifetime.
(define (pin [o : (&mut s (Outer r))]) : (&mut r (Outer r))
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of o) : (Ptr (&mut r (Outer r)))))))

(define (exercise [a : (& (arena.Arena r))]) : i64
  (let
    [cell (mk-cell a 20)]
    [outer : (Outer r) (Outer (Slot.Some cell))]
    [om (pin (&mut outer))]
    (match om.slot
      [(Slot.Some p)
        (let
          [y p]
          [v (& (deref y))]
          [n : i64 (deref v)]
          (set! (deref y) (+ n 2))
          (+ n (deref y)))]
      [(Slot.None) 0])))

(define (main) : i64
  (let
    [o (arena.make)]
    [total : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    total))