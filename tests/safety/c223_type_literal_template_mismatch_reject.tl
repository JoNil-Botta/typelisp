;; #10951 negative control: `(type Thing)` resolves to local `Thing`, so passing
;; `dep.Thing` to `(ident (type Thing) ...)` is rejected.
(import c223_enum_type_dep as dep)

(defstruct Thing
  (k i64)
  (l i64)
  (m i64))

(define (ident [comptime T : type] [x : T]) : T
  x)

(define (main) : i64
  (let
    [t : Thing (ident (type Thing) (dep.Thing 1))]
    t.k))