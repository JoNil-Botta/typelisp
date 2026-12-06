(import field_opacity_model as model)

(define (different? [a : (Array model.Sample 2)] [b : (Array model.Sample 2)]) : bool
  (!= a b))

(define (main) : i64
  0)