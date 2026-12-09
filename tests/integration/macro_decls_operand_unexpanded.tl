;; macro_decls_operand_unexpanded.tl - a `: Decls` macro inspects a declaration
;; operand as unexpanded source syntax; the `pick` call inside it expands only
;; after splicing (SPEC 3.7.1, #11151).
(import stdlib.comptime)

(defmacro (pick) : Expr
  `(if true
    7
    8))

(defmacro (body-is-if [d : Expr]) : Decls
  `(begin
    ,d
    (define (is-if) : i64
      ,(comptime.expr-int
        (if (comptime.expr-if?
          (comptime.expr-list-nth (comptime.expr-call-args d) 3))
          1
          0)))))

(body-is-if
  (define (f0) : i64
    (pick)))

(define (main) : i64
  (+ (* 10 (is-if)) (f0)))