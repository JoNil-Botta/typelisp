(import lec_um)

(defmacro (shadow) : Decls
  `(defenum Other
    (Sq i64)))

(lec_um.matched)

(shadow)

(define (main) : i64
  (go))