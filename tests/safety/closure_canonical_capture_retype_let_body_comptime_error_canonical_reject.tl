;; #9097: a let closure typed again for its capture class reports a comptime error in its body once; the place is a macro-built field node.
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
              (write-field
                c
                (comptime
                  (comptime.comptime-error
                    "closure body evaluated at compile time")))))]
        (put 1)))))

(define (main) : i64
  0)