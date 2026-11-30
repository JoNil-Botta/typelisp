;; #9097: a returned closure whose only use of the captured `&mut` is a field write; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (&mut holder (RefBox keep))]) : (-> (& keep i64) unit)
  (lambda ([q : (& keep i64)]) : unit
    (write-field b q)))

(define (main) : i64
  0)