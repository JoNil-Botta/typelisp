(import field_opacity_model as model)

(defstruct Message
  (reading model.Reading)
  (label String))

(define (different? [a : Message] [b : Message]) : bool
  (!= a b))

(define (main) : i64
  0)