;; Macro binders do not capture caller names; free names resolve at the definition site.
(import adversarial_surface_model as hm)
(import stdlib.comptime)

(defmacro (wrapped) : Expr
  (comptime.expr-int (+ 9223372036854775807 1)))

(defmacro (c8) : Expr
  (comptime.expr-int (cast (cast 300 : u8) : i64)))

(define g : i64
  9223372036854775807)

(define (helper) : i64
  1)

(define (main) : i64
  (let
    [tmp : i64 10]
    [helper : i64 5]
    (cond
      [(!= (hm.with-tmp tmp) 12) 1]
      [(!= (hm.call-helper) 40) 2]
      [(!= (wrapped) (+ g 1)) 3]
      [(!= (c8) 44) 4]
      [else 0])))