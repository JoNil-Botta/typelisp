(import decl_output_flat_scope_macros as macros)

(define (get) : i64
  9)

(define (offset) : i64
  9)

(defmacro (and [_xs : bool ...]) : bool
  (quote false))

(macros.emit (get))

(define (main) : i64
  (if (= (read-caller) 9)
    (read-generated)
    0))