(import binding_owner_decoy as d)

(defenum Other
  (Green)
  (Red))

(defmacro (green) : Expr
  `Green)

(define (main) : i64
  (let
    [x (green)]
    (+ x d.Green)))