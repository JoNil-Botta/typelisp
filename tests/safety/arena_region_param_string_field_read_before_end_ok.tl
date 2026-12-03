;; #9509: a parameter tagged with the arena region `r` beside its
;; `(:invalidate r)` owner is the owned struct in the ownership graph (the
;; arena tag is erased), so its scalar field is a place of its own. Reading it
;; before the arena ends is accepted.
(import stdlib.arena)

(defstruct Named
  (:lifetimes a)
  (name (in a String))
  (n i64))

(define (f [o : (arena.Arena r) (:invalidate r)] [nm : (in r (Named r))]) : i64
  (let
    [n : i64 nm.n]
    (arena.destroy-safe! o)
    n))

(define (main) : i64
  0)