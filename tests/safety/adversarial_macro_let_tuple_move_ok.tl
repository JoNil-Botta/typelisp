;; #7863 metamorphic macro corpus: a user binder passes through a macro built on `comptime.expr-let-scope`;
;; the program must be accepted.
(import stdlib.string)
(import stdlib.comptime)

(defmacro (c200-let [b : ExprBindingClause] [body : Expr ...]) : Expr
  (comptime.expr-let-scope
    (comptime.expr-binding-clause-name b)
    (comptime.expr-binding-clause-init b)
    `(begin
      ,@body)))

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (c200-let
    [t (tuple (string.copy "ab") (string.copy "cde"))]
    (let
      [x (take (tuple-ref t 0))]
      (+ (* 10 x) (take (tuple-ref t 1))))))