(import stdlib.comptime)

(define (offset) : i64
  4)

(defmacro (emit-get) : Decls
  `(define (get) : i64
    11))

(defmacro (permissions) : Module
  `(begin
    (module generated.flat.permissions)
    (defmacro (permitted) : bool
      (quote true))))

(defmacro (make-source) : Module
  `(begin
    (module generated.flat.scope)
    (emit-get)))

(defmacro (emit-sibling) : Decls
  `(begin
    (import (permissions))
    (defenum Generated
      (GeneratedValue i64))
    (define (sibling-value) : i64
      4)))

(defmacro (emit [caller : comptime.Expr]) : Decls
  `(begin
    (define (read-generated) : i64
      (cond
        [(and
            (permitted)
            (=
              (match (GeneratedValue (sibling-value))
                [(GeneratedValue n) n])
              (offset)))
          (get)]
        [else 0]))
    (define (read-caller) : i64
      ,caller)
    (emit-sibling)
    (import (make-source))))