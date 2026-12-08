;; #10331: a `&mut` behind a `Box` payload, or in a struct inside one, matched
;; through a mutable reference stays writable through an alias of the binding
;; (a join, a move); only a match through a shared reference makes it read-only.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Box (&mut r i64)))
  (None))

(defenum HolderSlot
  (:lifetimes r)
  (Some (Box (Holder r)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r))
  (held (HolderSlot r)))

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (&mut r i64)
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

;; `unsafe` only gives the holder's borrow the arena's lifetime.
(define (pin [o : (&mut s (Outer r))]) : (&mut r (Outer r))
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of o) : (Ptr (&mut r (Outer r)))))))

(define (bump
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [pick : bool]) : i64
  (+
    (match om.slot
      [(Slot.Some p)
        (let
          [y
            ;; lint-allow: identical-if-branches -- joins the borrowed payload
            (if pick
              p
              p)]
          (set! (deref (deref y)) (+ (deref (deref y)) 10))
          (deref (deref y)))]
      [(Slot.None) 0])
    (match om.held
      [(HolderSlot.Some p)
        (let
          [y p]
          (set! (deref (deref y).ptr) (+ (deref (deref y).ptr) 20))
          (deref (deref y).ptr))]
      [(HolderSlot.None) 0])))

(define (exercise [a : (& (arena.Arena r))]) : i64
  (let
    [outer : (Outer r)
      (Outer
        (Slot.Some (in-arena a (box (mk-cell a 5))))
        (HolderSlot.Some (in-arena a (box (Holder (mk-cell a 7))))))]
    [om (pin (&mut outer))]
    (bump a om true)))

(define (main) : i64
  (let
    [o (arena.make)]
    [result : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    result))