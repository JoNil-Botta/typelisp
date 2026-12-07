;; An imported enum value never binds to the importer's same-named enum.
(import adversarial_types_dep_colors as en)

(defenum Color
  (Blue i64)
  (Green)
  (Red))

(define (main) : i64
  (let
    [c : Color (en.mk-blue 4)]
    (match c
      [(Blue n) n]
      [_ 0])))