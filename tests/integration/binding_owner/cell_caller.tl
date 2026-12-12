(import colors as c)
(import cell as d)
(import cell.Green as selected)
(import colors.Green as chosen)

(defmacro (read) : Expr
  `(d.Green))

(define (main) : i64
  (when (!= (c.score (d.Green)) 1) (return 1))
  (when (!= (c.score (selected)) 1) (return 2))
  (when (!= (c.score (read)) 1) (return 3))
  (when (!= (c.score chosen) 2) (return 4))
  (when (!= (c.score (d.member)) 2) (return 5))
  (+ 40 (c.score (c.Green))))