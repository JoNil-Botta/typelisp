;; #7863 metamorphic macro corpus: a helper call is built by `comptime.expr-call`;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)
(import stdlib.comptime)

(defmacro (c200-call [f : Expr] [args : Expr ...]) : Expr
  (comptime.expr-call f args))

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (let
    [b (box (string.copy "abcdefg"))]
    [n (take (deref b))]
    (+ n (c200-call take (deref b)))))