;: Moving a non-Copy field out through `(deref box)` leaves the box partly
;: moved (#9292): its Copy field is still there to read (exit 3).
(import stdlib.string)

(defstruct Leaf
  (w i64)
  (s String))

(define (main) : i64
  (let
    [b : (Box Leaf) (box (Leaf 2 "s"))]
    [s : String (deref b).s]
    (+ (string.string-length s) (deref b).w)))