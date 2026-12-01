;; A direct read of plain Copy data through a borrowed vector rvalue is a copy
;; (SPEC 4.7.2, #8585).
(import stdlib.comptime)
(import stdlib.eq)
(import stdlib.vector)

(defmacro (for-each [vec : Expr] [body : Expr]) : unit
  `(let
    [idx : i64 0]
    (while (< idx (__tl-project-field-name ,vec "len"))
      (,body (array-ref (__tl-project-field-name ,vec "slots") idx))
      (set! idx (+ idx 1)))))

(defstruct Ball
  (x i64)
  (y i64))

(eq.gen Ball)

(import (vector.vector Ball) as bvec)

(defstruct World
  (balls bvec.Vec))

(define (draw-ball [ball : Ball]) : unit
  unit)

(define (draw-balls [world : (& a World)]) : unit
  (for-each (& world.balls) draw-ball))