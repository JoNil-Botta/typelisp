;; Provider A of a `cell` functor. Its instance module and provider B's share
;; the last name segment and the type name `Cell`, with different layouts.
(import stdlib.comptime)

(defmacro (cell [T : type]) : Module
  (let
    [module-name : Expr
      (expr-var (comptime.string-append "provider_a.generated." (type-key T)))]
    `(begin
      (module ,module-name)
      (defstruct Cell
        (tag u8)
        (value ,T))
      (define (make [value : ,T]) : Cell
        (Cell 1 value)))))