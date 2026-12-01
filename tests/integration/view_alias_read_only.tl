;; #10309: an alias of a `&mut` payload bound by a match through a shared
;; reference stays usable for reads, directly and through a join: only a write
;; through it, or moving it on, goes through the shared reference.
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
(define (pin [o : (& s (Outer r))]) : (& r (Outer r))
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of o) : (Ptr (& r (Outer r)))))))

(define (exercise [a : (& (arena.Arena r))] [pick : bool]) : i64
  (let
    [cell (mk-cell a 14)]
    [other (mk-cell a 1)]
    [outer : (Outer r) (Outer (Slot.Some cell))]
    [o (pin (& outer))]
    (match o.slot
      [(Slot.Some p)
        (let
          [q p]
          [direct : i64 (deref q)]
          [joined
            (if pick
              other
              q)]
          (+ (+ direct direct) (deref joined)))]
      [(Slot.None) 0])))

(define (main) : i64
  (let
    [o (arena.make)]
    [total : i64 (exercise (& o) false)]
    (arena.destroy-safe! o)
    total))