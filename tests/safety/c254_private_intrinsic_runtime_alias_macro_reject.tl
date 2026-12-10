;; #11186: importing stdlib.runtime and emitting `runtime.__tl_float_sqrt`
;; from a user macro cannot spoof RuntimePrivateIntrinsic in ordinary code.
(import stdlib.runtime)
(import stdlib.comptime)

(defmacro (steal [x : comptime.Expr]) : comptime.Expr
  `(runtime.__tl_float_sqrt ,x))

(define (main) : f64
  (steal 4.0))