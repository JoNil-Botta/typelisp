;; A macro names its own module's helper by a computed spelling with
;; `module-value-expr` (#11197); `expr-var` would resolve it at the use site.
(module mac)

(import stdlib.comptime)

(define (helper [x : i64]) : i64
  (+ x 1))

(defmacro (gen [name : Expr]) : Decls
  (let
    [callee : Expr
      (comptime.module-value-expr "mac" (comptime.string-append "hel" "per"))]
    `(begin
      (define (,name [x : i64]) : i64
        (,callee x)))))