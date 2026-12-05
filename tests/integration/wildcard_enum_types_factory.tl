(import wildcard_enum_types_def.*)

(defstruct Record
  (event Shape))

(define (make-square [side : i64]) : Shape
  (Square side))

(define (next-square [shape : Shape]) : Shape
  (match shape
    [(Square side) (Shape.Square (+ side 1))]
    [(Dot) (Square 1)]))

(define (make-record [side : i64]) : Record
  (let
    [shape : Shape (make-square side)]
    (Record (next-square shape))))