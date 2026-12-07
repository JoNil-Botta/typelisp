;; An imported template's match resolves bare variants in the template's module.
(import adversarial_types_dep_tpl_colors as en3)

(defenum Color
  (Blue i64)
  (Green)
  (Red))

(define (main) : i64
  (en3.score-t (type i64) (en3.Color.Blue 3)))