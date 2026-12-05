;; #10491 twin: a nested field of the moved arena-tagged parameter written and
;; read before the arena ends is accepted.
(import stdlib.arena)
(import stdlib.string)

(defstruct Named
  (:lifetimes a)
  (name (in a String))
  (n i64))

(defstruct Outer
  (:lifetimes a)
  (inner (Named a))
  (k i64))

(define (f [o : (arena.Arena r) (:invalidate r)] [ou : (in r (Outer r))]) : i64
  (let
    [m ou]
    (set! m.inner.n 5)
    (let
      [n : i64 m.inner.n]
      (arena.destroy-safe! o)
      n)))

(define (main) : i64
  0)