;; #10951: `(type Thing)` in a named module resolves to the local `Thing` for
;; `size-of`, comptime-type templates, and local defmacro transformers.
(module c223_type_literal_local_named_mod_ok)

(import stdlib.comptime)
(import c223_enum_type_dep as dep)

(defstruct Thing
  (k i64)
  (l i64)
  (m i64))

(defmacro (local-thing-size) : i64
  (comptime.expr-int (size-of (type Thing))))

(define (ident [comptime T : type] [x : T]) : T
  x)

(define (main) : i64
  (let
    [sz-local : i64 (comptime (size-of (type Thing)))]
    [sz-dep : i64 (comptime (size-of (type dep.Thing)))]
    [sz-macro : i64 (local-thing-size)]
    [t1 : Thing (ident (type Thing) (Thing 1 2 3))]
    [t2 : dep.Thing (ident (type dep.Thing) (dep.Thing 4))]
    (+ sz-local (+ sz-dep (+ sz-macro (+ (+ t1.k (+ t1.l t1.m)) t2.a))))))