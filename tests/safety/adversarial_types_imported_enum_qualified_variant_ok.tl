;; A qualified imported variant keeps the imported enum's tag when the importer declares a same-named enum.
(import adversarial_types_dep_colors as en)

(defenum Color
  (Blue i64)
  (Green)
  (Red))

(define (main) : i64
  (en.score (en.Color.Blue 3)))