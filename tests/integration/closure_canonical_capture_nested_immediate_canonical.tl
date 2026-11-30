;; #9097: a local closure inside an immediately called lambda; the place is a macro-built field node.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (store [p : (& keep i64)] [b : (&mut holder (RefBox keep))]) : unit
  ((lambda () : unit
      (let
        [put
          (lambda ([q : (& keep i64)]) : unit
            (write-field b q))]
        (put p)))))

(define (main) : i64
  (let
    [value : i64 42]
    [other : i64 1]
    [cell (RefBox (& other))]
    (store (& value) (&mut cell))
    (deref cell.value)))