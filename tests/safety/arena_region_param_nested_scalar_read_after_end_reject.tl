;; #10491 twin: a nested scalar field of the arena-tagged parameter read after
;; its arena ends is rejected, as its direct field is.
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
  (begin
    (arena.destroy-safe! o)
    ou.inner.n))

(define (main) : i64
  0)