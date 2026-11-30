;; #9097: a returned closure that owns a move-only capture named only by a field write; the place is a macro-built field node.
(defmacro (write-name [receiver : Expr] [value : Expr]) : Expr
  (comptime.expr-struct-set receiver "name" value))

(defstruct Owned
  (name String))

(define (make [o : Owned]) : (-> unit)
  (lambda () : unit
    (write-name o "b")))

(define (main) : i64
  0)