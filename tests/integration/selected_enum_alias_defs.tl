;; Enum reached through a selected alias by selected_enum_alias.tl, and a
;; macro whose parameter type is a selected alias of `stdlib.comptime.Expr`.
(module selected_enum_alias_defs)

(import stdlib.comptime.Expr as Syntax)

(defenum Shape
  (Sq i64)
  (Rect i64 i64)
  (Dot))

(defmacro (twice [body : Syntax]) : i64
  `(+ ,body ,body))