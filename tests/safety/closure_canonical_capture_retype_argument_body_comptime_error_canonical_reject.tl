;; #9097: an argument closure checked again over its captures reports a comptime error in its body once; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct Cell
  (value i64))

(define (apply [f : (-> i64 i64)]) : i64
  (f 2))

(define (main) : i64
  (let
    [c (Cell 1)]
    (apply
      (lambda ([n : i64]) : i64
        (begin
          (write-field c n)
          (write-field
            c
            (comptime
              (comptime.comptime-error "closure body evaluated at compile time")))
          n)))))