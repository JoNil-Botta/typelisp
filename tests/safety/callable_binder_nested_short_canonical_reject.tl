;; #9098: `keep` names the enclosing signature's lifetime, so the inner lambda is
;; fixed to it and a call cannot choose a shorter one.
(defmacro (write-field [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "value" value))

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (store [p : (& keep i64)] [b : (&mut holder (RefBox keep))]) : unit
  (let
    [outer
      (lambda () : unit
        (let
          [put
            (lambda ([q : (& keep i64)]) : unit
              (write-field b q))]
          (let
            [short : i64 5]
            (put (& short)))))]
    (outer)))

(define (main) : i64
  0)