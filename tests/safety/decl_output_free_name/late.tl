(import provider)

(defmacro (shadow) : Decls
  `(define (limit) : i64
    9))

(provider.emit)

(shadow)

(define (main) : i64
  (read-limit))