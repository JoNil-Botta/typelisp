;; #9097: the closure is passed as a plain function argument; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct Cell
  (value i64))

(define (take [f : (-> i64 unit)]) : unit
  (f 3))

(define (bump [c : (&mut h Cell)]) : unit
  (take
    (lambda ([n : i64]) : unit
      (write-field c n))))

(define (main) : i64
  0)