(import colors as c)
(import colors.Green as fresh)

(define (red) : c.Color
  c.Red)

;; lint-allow: global-name-case -- distinguish this cell from the result's variant.
(define Green : (-> c.Color)
  red)

(defmacro (member) : Expr
  `fresh)