;; #7863 metamorphic macro corpus: a helper call is built by `comptime.expr-call`;
;; the program must be accepted.
(import stdlib.string)
(import stdlib.comptime)

(defmacro (c200-call [f : Expr] [args : Expr ...]) : Expr
  (comptime.expr-call f args))

(defenum Msg
  (Text String)
  (Num i64))

(define (size [m : (& Msg)]) : i64
  (match m
    [(Text s) (string.string-length s)]
    [(Num n) n]))

(define (main) : i64
  (let
    [m (Msg.Text (string.copy "hello"))]
    (+ (size (& m)) (c200-call size (& m)))))