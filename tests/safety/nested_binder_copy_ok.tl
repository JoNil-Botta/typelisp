;; A nested Copy payload keeps its old value after replacing the variant.
(import stdlib.arena)

(defstruct Sub
  (n i64))

(defstruct Pay
  (:lifetimes r)
  (sub Sub)
  (link (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Pay r))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (ex [_a : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (let
    [copied
      (match om.slot
        [(Slot.Some (Pay sub _)) sub]
        [_ (Sub 0)])]
    (let
      [q (&mut om.slot)]
      (set! (deref q) (Slot.None)))
    copied.n))

(define (exercise [a : (& (arena.Arena r))]) : i64
  (let
    [cell (in-arena a (box (cast 7 : i64)))]
    [outer
      (in-arena a (box (Outer (Slot.Some (Pay (Sub 42) (&mut (deref cell)))))))]
    (ex a (&mut (deref outer)))))

(define (main) : i64
  (let
    [a (arena.make)]
    [n (exercise (& a))]
    (arena.destroy-safe! a)
    n))