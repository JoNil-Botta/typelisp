;; #9090: imported function values convert by place as local ones do: a
;; renamed binding, a struct field, a callback and a fixed callback.
(import callable_binder_alpha_imported_dep as dep)

(define (local-read [q : (& w i64)]) : i64
  (deref q))

(define (main) : i64
  (let
    [get : (-> (& y i64) i64) dep.read-it]
    [ops (dep.Ops local-read)]
    [g ops.get]
    [ident : (-> (& i64) (& i64)) dep.id]
    [x : i64 1]
    (-
      (+
        (get (& x))
        (dep.apply2
          (lambda ([q : (& i64)]) : i64
            (deref q)))
        (dep.use-fixed (& x) dep.read-it)
        (g (ident (& x))))
      3)))