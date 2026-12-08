;; #7863 metamorphic macro corpus: a user binder passes through a macro built on `comptime.expr-let-scope`;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.comptime)

(defmacro (c200-let [b : ExprBindingClause] [body : Expr ...]) : Expr
  (comptime.expr-let-scope
    (comptime.expr-binding-clause-name b)
    (comptime.expr-binding-clause-init b)
    `(begin
      ,@body)))

(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(define (main) : i64
  (c200-let [h (Handle 5)] (close-handle h) (close-handle h) closed))