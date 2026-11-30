;; #9097: a let closure typed again for its capture class folds the comptime value in its body; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct Cell
  (value i64))

(define (bump [c : (&mut h Cell)]) : unit
  ((lambda () : unit
      (let
        [put
          (lambda ([n : i64]) : unit
            (begin
              (write-field c n)
              (write-field c (+ n (comptime (+ 40 1))))))]
        (put 1)))))

(define (main) : i64
  (let
    [c (Cell 1)]
    (bump (&mut c))
    c.value))