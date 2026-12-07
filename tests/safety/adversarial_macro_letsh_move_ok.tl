;; #7863 metamorphic macro corpus: a user binder passes through a macro (`expr-let-scope`) under a same-named macro binder;
;; the program must be accepted.
(import stdlib.string)
(import stdlib.comptime)

(defmacro (c200-let [b : ExprBindingClause] [body : Expr ...]) : Expr
  `(let
    [s : i64 999]
    ,(comptime.expr-let-scope
      (comptime.expr-binding-clause-name b)
      (comptime.expr-binding-clause-init b)
      `(begin
        ,@body))))

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (c200-let
    [s (string.copy "abcd")]
    (let
      [n (take s)]
      (+ n 1))))