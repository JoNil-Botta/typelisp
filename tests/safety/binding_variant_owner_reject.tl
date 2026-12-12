(import binding_variant_provider as v)

(defenum Decoy
  (Empty))

(define (read) : Decoy
  (v.blank))

(define (main) : i64
  42)