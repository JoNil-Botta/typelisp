;; #10951: `(type Thing)` in the root module resolves to the local `Thing`, not an
;; imported module's `Thing`, for both `size-of` and comptime-type template calls.
(import c223_enum_type_dep as dep)

(defstruct Thing
  (k i64)
  (l i64)
  (m i64))

(define (ident [comptime T : type] [x : T]) : T
  x)

(define (main) : i64
  (let
    [sz-local : i64 (comptime (size-of (type Thing)))]
    [sz-dep : i64 (comptime (size-of (type dep.Thing)))]
    [t1 : Thing (ident (type Thing) (Thing 1 2 3))]
    [t2 : dep.Thing (ident (type dep.Thing) (dep.Thing 4))]
    [t3 : Thing (dep.ident-dep (type Thing) (Thing 5 6 7))]
    (+
      sz-local
      (+ sz-dep (+ (+ t1.k (+ t1.l t1.m)) (+ t2.a (+ t3.k (+ t3.l t3.m))))))))