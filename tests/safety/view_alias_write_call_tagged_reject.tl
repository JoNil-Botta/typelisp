;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so passing an alias of it
;; as a `&mut` argument is a mutable borrow through the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (poke [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (set! (deref x) 9)
  0)

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [q p]
        (poke _owner q))]
    [(Slot.None) 0]))

(define (main) : i64
  0)