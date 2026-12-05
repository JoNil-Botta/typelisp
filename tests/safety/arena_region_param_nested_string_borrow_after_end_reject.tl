;; #10491 twin: a borrow of a nested arena String field used after the arena
;; ends is rejected.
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
    [s (& ou.inner.name)]
    (arena.destroy-safe! o)
    (string.string-length s)))

(define (main) : i64
  0)