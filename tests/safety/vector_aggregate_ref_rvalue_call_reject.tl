;; A direct read of a Copy aggregate that holds a raw pointer through a
;; borrowed vector rvalue keeps the borrow's region.
;; The diagnostic must blame the caller's borrowed vector, not the macro body.
(defmacro (for-each [vec : Expr] [body : Expr]) : unit
  `(let
    [idx : i64 0]
    (while (< idx (__tl-project-field-name ,vec "len"))
      (,body (array-ref (__tl-project-field-name ,vec "slots") idx))
      (set! idx (+ idx 1)))))

(defstruct Ball
  (x i64)
  (y (Ptr i64)))

(defstruct Balls
  (slots (__tl_dyn-array Ball))
  (len i64))

(defstruct World
  (balls Balls))

(define (draw-ball [ball : Ball]) : unit
  unit)

(define (draw-balls [world : (& a World)]) : unit
  (for-each (& world.balls) draw-ball))