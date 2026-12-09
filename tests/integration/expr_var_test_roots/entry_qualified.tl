;; #7920: `comptime.expr-var` names an imported helper through a module-qualified
;; String literal; pruning marks its leaf like a reference.
(import stdlib.comptime)
(import stdlib.io)

;; Lint sees no use: the import is named only by the string literal below.
;; lint-allow: unused-import
(import lib)

(defmacro (gen [name : Expr]) : Decls
  (let
    [callee : Expr (comptime.expr-var "lib.step-helper")]
    `(begin
      (define (,name [x : i64]) : i64
        (,callee x)))))

(gen probe)

(test
  probe-works
  (if (= (probe 41) 42)
    unit
    (io.panic "probe mismatch")))

(define (main) : i64
  (probe 41))