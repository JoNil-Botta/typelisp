(import provider)

(defmacro (late) : Decls
  '(defenum Choice
    (A i64)))

(provider.emit)

(late)

(define (main) : i64
  (read))