;; #9509: reading the scalar field of a parameter tagged with the arena
;; region `r` (a struct holding an arena owner) after its `(:invalidate r)`
;; owner ends the arena is rejected.
(import stdlib.arena)

(defstruct Level
  (:lifetimes owner)
  (arena (arena.Arena owner))
  (name (in owner String))
  (score i64))

(define (f [o : (arena.Arena r) (:invalidate r)] [lv : (in r (Level r))]) : i64
  (begin
    (arena.destroy-safe! o)
    lv.score))

(define (main) : i64
  0)