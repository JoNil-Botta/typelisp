;; #7863 metamorphic macro corpus: a helper call is built by `comptime.expr-call`;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)
(import stdlib.comptime)

(defmacro (c200-call [f : Expr] [args : Expr ...]) : Expr
  (comptime.expr-call f args))

(defstruct Pair
  (a String)
  (b String))

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (steal [p : (& Pair)]) : i64
  (c200-call take p.a))

(define (main) : i64
  (let
    [p (Pair (string.copy "abc") (string.copy "d"))]
    (steal (& p))))