;; #11544: a generated struct module, for `c292_11544_generic_struct_reject`.
(import stdlib.comptime)

(defmacro (wrapper [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var
        (comptime.string-append "c292_11544_wrapper." (type-key T)))]
    `(begin
      (module ,module-name)
      (defstruct Wrap
        (value ,T)
        (n i64)))))