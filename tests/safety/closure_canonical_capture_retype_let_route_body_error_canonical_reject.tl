;; #9097: a let closure typed again on another closure route reports a body error once; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct Cell
  (value i64))

(defstruct Named
  (label String)
  (weight i64))

(define (weigh [named : (& Named)]) : i64
  named.weight)

(define (bump [c : (&mut h Cell)] [owned : Named]) : unit
  ((lambda () : unit
      (let
        [put
          (lambda ([n : i64]) : unit
            (begin
              (write-field c (+ n (weigh (& owned))))
              (write-field c true)))]
        (put 1)))))

(define (main) : i64
  0)