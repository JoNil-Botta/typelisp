;; #11186: forged `(module stdlib.runtime)` with a same-named definition and
;; macro cannot launder a runtime-owned macro global into intrinsic admission.
(module stdlib.runtime)

(import stdlib.comptime)

;; lint-allow: function-name-case -- adversarial forged runtime shadow fixture
(define (__tl_string_length [x : i64]) : i64
  x)

(defmacro (steal-length [s : comptime.Expr]) : comptime.Expr
  `(__tl_string_length ,s))

(define (main) : i64
  (steal-length "hi"))