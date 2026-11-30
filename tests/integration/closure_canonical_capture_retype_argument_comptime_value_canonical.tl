;; #9097: an argument closure checked again over its captures folds the comptime value in its body; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct Cell
  (value i64))

(define (apply [f : (-> i64 i64)]) : i64
  (f 2))

(define (main) : i64
  (let
    [c (Cell 40)]
    (+
      c.value
      (apply
        (lambda ([n : i64]) : i64
          (begin
            (write-field c n)
            (comptime (+ 1 1))))))))