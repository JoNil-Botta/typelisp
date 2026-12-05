;; #9292: moving a non-Copy field out through `(deref box)` leaves the box
;; partly moved, so a later use of the whole contents is a use after move.
(import stdlib.string)

(defstruct Leaf
  (w i64)
  (s String))

(define (main) : i64
  (let
    [b : (Box Leaf) (box (Leaf 2 "s"))]
    [s : String (deref b).s]
    [l : Leaf (deref b)]
    (+ (string.string-length s) l.w)))