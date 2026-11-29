(defmacro (emit) : Decls
  `(define (read) : i64
    (match (Choice.A 11)
      [(Choice.A n) n])))