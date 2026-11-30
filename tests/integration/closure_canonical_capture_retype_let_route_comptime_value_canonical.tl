;; #9097: a let closure typed again on another closure route folds the comptime value in its body; the place is a macro-built field node.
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
              (write-field c (weigh (& owned)))
              (write-field c (+ n (comptime (+ 40 1))))))]
        (put 1)))))

(define (main) : i64
  (let
    [c (Cell 1)]
    (bump (&mut c) (Named "weight" 1))
    c.value))