(import binding_owner_decoy.*)
(import adversarial_types_dep_colors as colors)

;; Only a qualified import leaves an unrelated Green out of scope.
(define (main) : i64
  (colors.score Green))