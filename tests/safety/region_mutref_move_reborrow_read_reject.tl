;; #9536: the parameter is the reference itself, so a read through it while a
;; mutable reborrow of its referent is live conflicts, as for any `&mut`.
(import stdlib.arena)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [inner (&mut (deref x))]
    [seen : i64 (deref x)]
    [wrote : unit (set! (deref inner) seen)]
    [read : i64 (deref inner)]
    (arena.destroy-safe! owner)
    read))

(define (main) : i64
  0)