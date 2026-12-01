(import stdlib.format)
(import stdlib.io)

(defstruct Vector2D
  (x i64)
  (y i64))

(define (to-string [value : (& value Vector2D)]) : String
  (format.format "({}, {})" value.x value.y))

(define (format-write
  [value : (& value Vector2D)]
  [formatter : (&mut formatter format.Formatter)]) : unit
  (format.formatter-write-string! formatter (to-string value)))

(define (main) : i64
  (let
    ;; Referenced by the generated lexical capture.
    ;; lint-allow: unused-variable
    [vector (Vector2D 3 4)]
    (io.println "{}" (format.format "{vector}")))
  0)