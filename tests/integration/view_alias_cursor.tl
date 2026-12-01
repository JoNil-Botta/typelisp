;; #10309: a cursor steps to the `&mut` payload of a match through `&mut` and
;; writes through it; the matched path is not used again.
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
    [start (mk-cell a 1)]
    [next (mk-cell a 20)]
    [outer : (Outer r) (Outer (Slot.Some next))]
    [om (pin (&mut outer))]
    [cur : (&mut r i64) start]
    (set! (deref cur) (+ (deref cur) 1))
    (match om.slot
      [(Slot.Some p) (set! cur p)]
      [(Slot.None) unit])
    (set! (deref cur) (+ (deref cur) 22))
    (deref cur)))

(define (main) : i64
  (let
    [o (arena.make)]
    [total : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    total))