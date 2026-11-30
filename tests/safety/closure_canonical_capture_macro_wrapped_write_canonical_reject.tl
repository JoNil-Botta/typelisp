;; #9097: the lambda is the expansion of a macro; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defmacro (wrap [f : Expr]) : Expr
  f)

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (&mut holder (RefBox keep))]) : (-> (& keep i64) unit)
  (wrap
    (lambda ([q : (& keep i64)]) : unit
      (write-field b q))))

(define (main) : i64
  0)