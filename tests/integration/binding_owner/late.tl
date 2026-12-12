;; The import is indexed before this declaration exists.
(defmacro (publish) : Decls
  `(define extra : i64
    40))

(publish)