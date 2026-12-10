;; #11186: importing stdlib.runtime and emitting `runtime.__tl_string_length`
;; from a user macro cannot spoof RuntimePrivateIntrinsic in CTFE.
(import stdlib.runtime)
(import stdlib.comptime)

(defmacro (steal [s : comptime.Expr]) : comptime.Expr
  `(comptime (runtime.__tl_string_length ,s)))

(define (main) : i64
  (steal "hello"))