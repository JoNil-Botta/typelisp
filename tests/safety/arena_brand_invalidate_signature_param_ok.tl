;; #9256: a parameter of the invalidating signature does not shadow the
;; brand, which is bound after the parameters, so a borrow of it carries the
;; brand's lifetime. It may be held under a local's: the alias is read before
;; the destroy.
(import stdlib.arena)

(define (f [owner : (arena.Arena r) (:invalidate r)] [r : i64]) : i64
  (let
    [k : i64 0]
    [alias : (& k i64) (& r)]
    [n : i64 (deref alias)]
    (arena.destroy-safe! owner)
    n))

(define (main) : i64
  (f (arena.make) 42))