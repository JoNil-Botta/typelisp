;; #11196: a test harness prunes declarations its tests do not reach. Pruning
;; runs after macro expansion, so a declaration `comptime.expr-var` names
;; through a computed String stays reachable.
(import stdlib.comptime)
(import stdlib.io)

(define base-offset : i64
  1)

(define (helper [x : i64]) : i64
  (+ x base-offset))

(defmacro (gen [name : Expr]) : Decls
  (let
    [callee : Expr (comptime.expr-var (comptime.string-append "hel" "per"))]
    [offset : Expr
      (comptime.expr-var (comptime.string-append "base-" "offset"))]
    `(begin
      (define (,name [x : i64]) : i64
        (- (,callee x) ,offset)))))

(gen probe)

(test
  probe-works
  (if (= (probe 42) 42)
    unit
    (io.panic "probe mismatch")))

(define (main) : i64
  (probe 42))