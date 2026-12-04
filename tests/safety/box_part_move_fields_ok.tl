;; #9292: moving a field out of `(deref bx)` is a partial move of the box
;; contents, so the other field still moves out (exit 5).
(import stdlib.string)

(defstruct Pair
  (a String)
  (b String))

(define (main) : i64
  (let
    [bx : (Box Pair) (box (Pair "xy" "abc"))]
    [x : String (deref bx).a]
    [y : String (deref bx).b]
    (+ (string.string-length x) (string.string-length y))))