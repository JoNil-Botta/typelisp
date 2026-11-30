;; #9097: a `&mut`-capturing closure is aliased (SPEC 3.10.4); the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (store [p : (& keep i64)] [b : (&mut holder (RefBox keep))]) : unit
  (let
    [put
      (lambda ([q : (& keep i64)]) : unit
        (write-field b q))]
    (let
      [alias put]
      (alias p))))

(define (main) : i64
  0)