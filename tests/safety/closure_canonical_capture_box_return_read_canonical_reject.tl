;; #9097: a boxed closure that reads through a captured reference; the place is a macro-built field node.
(defmacro (read-field [receiver : Expr]) : Expr
  (comptime.expr-struct-get receiver "value"))

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (& holder (RefBox keep))]) : (Box (-> i64))
  (box
    (lambda () : i64
      (deref (read-field b)))))

(define (main) : i64
  0)