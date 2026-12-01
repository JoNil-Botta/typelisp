(import lec_um)

(defmacro (shadow) : Decls
  `(defstruct Cell
    (v i64)
    (w i64)))

(lec_um.typed)

(shadow)

(define (main) : i64
  (go))