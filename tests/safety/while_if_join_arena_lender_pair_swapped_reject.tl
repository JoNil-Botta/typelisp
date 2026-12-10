;; #11144 negative: reassigning a multi-lifetime struct in the arena-lender lane
;; must check positional shape equality before redirecting a projected field
;; read, so `v.s` cannot drop lender `a1` and allow a use-after-destroy.
(import stdlib.arena)

(defstruct Wrap
  (:lifetimes a)
  (f (in a (-> i64 i64))))

(defstruct Pair
  (:lifetimes a b)
  (r (Wrap a))
  (s (Wrap b)))

(define (main) : i64
  (let
    [a1 (arena.make)]
    [a2 (arena.make)]
    [a3 (arena.make)]
    [k1 : i64 1]
    [k2 : i64 2]
    [k3 : i64 3]
    [k4 : i64 4]
    [f1
      (in-arena
        a2
        (lambda ([x : i64]) : i64
          (+ x k1)))]
    [f2
      (in-arena
        a2
        (lambda ([x : i64]) : i64
          (+ x k2)))]
    [f3
      (in-arena
        a2
        (lambda ([x : i64]) : i64
          (+ x k3)))]
    [f4
      (in-arena
        a1
        (lambda ([x : i64]) : i64
          (+ x k4)))]
    [v : (Pair a3 a2) (Pair (Wrap f1) (Wrap f2))]
    (set! v (ann (Pair (Wrap f3) (Wrap f4)) : (Pair a2 a1)))
    (let
      [out v.s]
      (arena.destroy-safe! a1)
      (out.f 0))))