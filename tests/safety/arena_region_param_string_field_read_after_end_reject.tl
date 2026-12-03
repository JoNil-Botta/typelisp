;; #9509: reading the scalar field of a parameter tagged with the arena
;; region `r` after its `(:invalidate r)` owner ends the arena is rejected.
(import stdlib.arena)

(defstruct Named
  (:lifetimes a)
  (name (in a String))
  (n i64))

(define (f [o : (arena.Arena r) (:invalidate r)] [nm : (in r (Named r))]) : i64
  (begin
    (arena.destroy-safe! o)
    nm.n))

(define (main) : i64
  0)