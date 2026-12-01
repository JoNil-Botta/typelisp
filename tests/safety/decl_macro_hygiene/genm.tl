;; `genm` binds no `limit`: the template's reference is unbound (SPEC 3.7.2).
(defmacro (emit) : Decls
  `(define (read-limit) : i64
    (limit)))