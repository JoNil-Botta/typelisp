(import lec_um)

(defmacro (shadow) : Decls
  `(define (get) : i64
    9))

(lec_um.forwarded)

(shadow)

(define (main) : i64
  (go))