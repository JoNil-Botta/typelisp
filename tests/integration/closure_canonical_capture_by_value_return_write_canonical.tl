;; #9097: a returned closure writes a field of its own by-value capture; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct Cell
  (value i64))

(define (make [c : Cell]) : (-> i64 i64)
  (lambda ([n : i64]) : i64
    (write-field c n)
    n))

(define (main) : i64
  ((make (Cell 1)) 42))