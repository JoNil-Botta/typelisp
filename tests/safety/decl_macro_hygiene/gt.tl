;; `gt` binds no `Lim`: the template's type is unbound (SPEC 3.7.2).
(defmacro (emit) : Decls
  `(define (read-lim [x : Lim]) : i64
    0))