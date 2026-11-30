;; #9536: a wrapper that is the only carrier of the arena region is not
;; dropped, so a helper cannot return the reference past the arena's end.
(import stdlib.arena)

(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut q i64))]) : i64
  (let
    [back (id-ref x)]
    (arena.destroy-safe! owner)
    (deref back)))

(define (main) : i64
  0)