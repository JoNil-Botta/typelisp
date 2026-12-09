;; macro_decls_operand_define.tl - a function handed unchanged to a `: Decls`
;; macro keeps its parameters inside a nested expression macro (#11151).
(defmacro (fz-decl [d : Expr]) : Decls
  d)

(fz-decl
  (define (sc0 [k : i64]) : i64
    (let
      [j : i64 k]
      (when (< j 0) (set! j 2))
      j)))

(define (main) : i64
  (sc0 3))