;; #9509: a parameter tagged with the arena region `r` whose struct holds an
;; arena owner and a region string field, beside its `(:invalidate r)` owner:
;; reading its scalar field before the arena ends is accepted.
(import stdlib.arena)

(defstruct Level
  (:lifetimes owner)
  (arena (arena.Arena owner))
  (name (in owner String))
  (score i64))

(define (f [o : (arena.Arena r) (:invalidate r)] [lv : (in r (Level r))]) : i64
  (let
    [n : i64 lv.score]
    (arena.destroy-safe! o)
    n))

(define (main) : i64
  0)