;; #10491 twin: a borrow of the nested struct field read through after the
;; arena ends is rejected.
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
    [v (& ou.inner)]
    (arena.destroy-safe! o)
    v.n))

(define (main) : i64
  0)