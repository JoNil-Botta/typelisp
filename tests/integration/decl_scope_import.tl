(defmacro (flat) : Decls
  '(begin
    (import decl_scope_dep.*)
    (define (read-import) : i64
      (get))))

(flat)

(define (main) : i64
  (read-import))