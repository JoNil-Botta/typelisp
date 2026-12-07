;; #7863 metamorphic macro corpus: a user binder passes through a macro built on `comptime.expr-let-scope`;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)
(import stdlib.comptime)

(defmacro (c200-let [b : ExprBindingClause] [body : Expr ...]) : Expr
  (comptime.expr-let-scope
    (comptime.expr-binding-clause-name b)
    (comptime.expr-binding-clause-init b)
    `(begin
      ,@body)))

(define (main) : i64
  (c200-let
    [s (string.copy "abcd")]
    (let
      [f
        (lambda () : i64
          (string.string-length (& s)))]
      (+ (f) (string.string-length (& s))))))