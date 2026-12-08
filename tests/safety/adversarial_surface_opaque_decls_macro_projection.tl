;; A Decls macro cannot emit a function projecting an opaque field.
(import adversarial_surface_model as om)

(defmacro (mk-peek) : Decls
  `(define (peek [s : (& om.Secret)]) : i64
    s.key))

(mk-peek)

(define (main) : i64
  0)