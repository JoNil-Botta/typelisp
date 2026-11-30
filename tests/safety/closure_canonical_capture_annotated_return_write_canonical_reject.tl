;; #9097: an annotated binding of the closure is returned; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (&mut holder (RefBox keep))]) : (-> (& keep i64) unit)
  (let
    [f : (-> (& keep i64) unit)
      (lambda ([q : (& keep i64)]) : unit
        (write-field b q))]
    f))

(define (main) : i64
  0)