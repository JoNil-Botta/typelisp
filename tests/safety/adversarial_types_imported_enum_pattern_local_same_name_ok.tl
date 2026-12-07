;; Bare patterns over an imported enum resolve against it, not the importer's same-named enum.
(import adversarial_types_dep_colors as en)

(defenum Color
  (Blue i64)
  (Green)
  (Red))

(define (f [c : en.Color]) : i64
  (match c
    [(Blue n) n]
    [Green 2]
    [Red 1]))

(define (main) : i64
  (f (en.mk-blue 5)))