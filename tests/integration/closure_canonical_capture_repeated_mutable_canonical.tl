;; #9097: an exclusive local closure is called twice; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct Cell
  (value i64))

(define (bump [c : (&mut h Cell)]) : unit
  (let
    [f
      (lambda ([n : i64]) : unit
        (write-field c n))]
    (f 41)
    (f 42)))

(define (main) : i64
  (let
    [c (Cell 1)]
    (bump (&mut c))
    c.value))