;; #9536: a helper's result holding the moved reference ends with the arena.
(import stdlib.arena)

(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [back (id-ref x)]
    (arena.destroy-safe! owner)
    (deref back)))

(define (main) : i64
  0)