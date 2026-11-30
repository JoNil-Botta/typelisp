;; #9097: a lambda parameter shadows the enclosing binding, which is not captured; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct Cell
  (value i64))

(define (main) : i64
  (let
    [c (Cell 42)]
    [f
      (lambda ([c : Cell]) : i64
        (write-field c 7)
        0)]
    (+ (f (Cell 1)) c.value)))