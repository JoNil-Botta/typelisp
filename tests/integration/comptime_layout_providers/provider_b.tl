;; Provider B of a `cell` functor: the same instance module suffix and type
;; name `Cell` as provider A, laid out wider.
(import stdlib.comptime)

(defmacro (cell [T : type]) : Module
  (let
    [module-name : Expr
      (expr-var (comptime.string-append "provider_b.generated." (type-key T)))]
    `(begin
      (module ,module-name)
      (defstruct Cell
        (value ,T)
        (lo i64)
        (hi i64)
        (tag u8))
      (define (make [value : ,T]) : Cell
        (Cell value 2 3 4)))))