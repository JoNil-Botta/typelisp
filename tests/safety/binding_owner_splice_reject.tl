(import binding_owner_decoy)
(import adversarial_types_dep_colors as colors)

(defmacro (score [v : Expr]) : i64
  `(colors.score ,v))

;; Caller syntax denotes the local, even in a contextual enum position.
(define (main) : i64
  (let
    [Green : i64 77]
    (score Green)))