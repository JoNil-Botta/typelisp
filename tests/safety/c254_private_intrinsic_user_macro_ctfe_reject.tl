;; #11186: user macro transformer body cannot call compiler-private intrinsics in CTFE.
(import stdlib.comptime)

(defmacro (ctfe-len [text : String]) : comptime.Expr
  (comptime.expr-int (__tl_string_length text)))

(define (main) : i64
  (ctfe-len "hi"))