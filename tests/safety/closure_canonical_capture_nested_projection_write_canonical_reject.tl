;; #9097: a field write two projections below the captured `&mut`; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defmacro (read-inner [receiver : Expr]) : Expr
  (comptime.expr-struct-get receiver "inner"))

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(defstruct Outer
  (:lifetimes keep)
  (inner (RefBox keep)))

(define (make [o : (&mut holder (Outer keep))]) : (Box (-> (& keep i64) unit))
  (box
    (lambda ([q : (& keep i64)]) : unit
      (write-field (read-inner o) q))))

(define (main) : i64
  0)