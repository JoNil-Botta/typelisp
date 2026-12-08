;; An imported expression macro's bare variant resolves in the macro's module.
(import adversarial_types_dep_tpl_colors as en3)

(defenum Color
  (Blue i64)
  (Green)
  (Red))

(define (main) : i64
  (en3.score-blue3))