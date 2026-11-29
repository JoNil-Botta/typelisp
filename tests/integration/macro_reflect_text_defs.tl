(import stdlib.comptime)

(define reflected-value : i64
  11)

(defmacro (name-text [e : Expr]) : String
  (match e
    [(comptime.Expr.Var name) (comptime.expr-string name)]
    [_ (comptime.expr-string "")]))

(defmacro (name-reference [e : Expr]) : i64
  (match e
    [(comptime.Expr.Var name) (comptime.expr-var name)]
    [_ `0]))

(defmacro (text-reference [e : Expr]) : i64
  (match e
    [(comptime.Expr.Var name)
      (comptime.expr-var
        (comptime.expr-string-value (comptime.expr-string name)))]
    [_ `0]))

(defmacro (count-text) : String
  `(name-text count))

(defmacro (unbound-text) : String
  `(name-text unbound))

(defmacro (definition-reference) : i64
  `(name-reference reflected-value))

(defmacro (caller-reference) : i64
  `(text-reference reflected-value))