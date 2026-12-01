;; Names the generated module that holds this output declares.
(defmacro (extra) : Decls
  `(begin
    (define (wrap [r : Res]) : i64
      (val r))
    (define (rd) : i64
      (wrap (mk-ok)))))