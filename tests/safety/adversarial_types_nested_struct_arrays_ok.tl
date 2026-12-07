;; A padded struct stored deep in nested fixed arrays reads back every field.
(defstruct P
  (x u8)
  (y i64)
  (z u16))

(defstruct G
  (cells (Array (Array P 3) 4)))

(define (main) : i64
  (let
    [g : G (G (make-array (Array P 3) 4))]
    (begin
      (set!
        (array-ref (array-ref g.cells 3) 2)
        (P (cast 1 : u8) 90 (cast 9 : u16)))
      (let
        [p : P (array-ref (array-ref g.cells 3) 2)]
        (+ (cast p.x : i64) (+ p.y (cast p.z : i64)))))))