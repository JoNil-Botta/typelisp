;; #10491 twin: a nested field of the parameter read after the parameter was
;; moved is rejected.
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
    (+
      ou.inner.n
      (begin
        (arena.destroy-safe! o)
        0))))

(define (main) : i64
  0)