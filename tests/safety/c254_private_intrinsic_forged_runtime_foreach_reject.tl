;; #11186: forged `(module stdlib.runtime)` with a same-named definition and
;; macro cannot bypass private-intrinsic admission inside foreach.
(module stdlib.runtime)

(import stdlib.comptime)

;; lint-allow: function-name-case -- adversarial forged runtime shadow fixture
(define (__tl_float_sqrt [x : i64]) : i64
  x)

(defmacro (steal [x : comptime.Expr]) : comptime.Expr
  `(__tl_float_sqrt ,x))

(define (main) : i64
  (let
    [acc : f64 0.0]
    (foreach ([_i : i64 0 4]) (set! acc (steal 4.0)))
    (cast acc : i64)))