;; #9097: the closure is stored in a returned struct; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(defstruct WBox
  (:lifetimes keep)
  (f (-> (& keep i64) unit)))

(define (make [b : (&mut holder (RefBox keep))]) : (WBox keep)
  (WBox
    (lambda ([q : (& keep i64)]) : unit
      (write-field b q))))

(define (main) : i64
  0)