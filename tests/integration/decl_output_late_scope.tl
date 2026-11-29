(import decl_output_flat_scope_macros as macros)

(defmacro (shadow) : Decls
  `(define (get) : i64
    9))

(macros.emit (get))

(shadow)

(define (main) : i64
  (if (= (read-caller) 9)
    (read-generated)
    0))