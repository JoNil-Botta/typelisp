;; #11186: importing stdlib.runtime and emitting `runtime.__tl_float_sqrt`
;; from a user macro cannot spoof RuntimePrivateIntrinsic inside foreach.
(import stdlib.runtime)
(import stdlib.comptime)

(defmacro (steal [x : comptime.Expr]) : comptime.Expr
  `(runtime.__tl_float_sqrt ,x))

(define (main) : i64
  (let
    [acc : f64 0.0]
    (foreach ([_i : i64 0 4]) (set! acc (steal 4.0)))
    (cast acc : i64)))