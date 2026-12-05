;; #10491 twin: a nested field read after its enclosing field was moved out is
;; rejected.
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
    [nm : (Named r) ou.inner]
    (+
      ou.inner.n
      (begin
        (arena.destroy-safe! o)
        0))))

(define (main) : i64
  0)