;; #10491: a nested field of a parameter tagged with the arena region `r`
;; beside its `(:invalidate r)` owner (`ou.inner.n`, `ou.inner.name`) is a place
;; of the owned struct, as its direct field `ou.k` is: typing's dereference of
;; the owned value names the value itself. Read before the arena ends.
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
    [n : i64 ou.inner.n]
    [len : i64 (string.string-length (& ou.inner.name))]
    [k : i64 ou.k]
    (arena.destroy-safe! o)
    (+ n len k)))

(define (main) : i64
  (let
    [ar (arena.make)]
    [ou (in-arena ar (Outer (Named (string.copy "abc") 37) 2))]
    (f ar ou)))