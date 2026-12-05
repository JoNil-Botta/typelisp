(import stdlib.comptime)

(defmacro (make-family [name : Expr]) : Module
  (let
    [module-name : Expr (comptime.expr-var (comptime.expr-string-value name))]
    `(begin
      (module ,module-name)
      (defstruct Payload
        (value i64))
      (define (answer) : i64
        42))))