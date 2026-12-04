;; #9292: after field `a` moves out of the box contents, field `b` is still
;; there to borrow (exit 5).
(import stdlib.string)

(defstruct Pair
  (a String)
  (b String))

(define (main) : i64
  (let
    [bx : (Box Pair) (box (Pair "xy" "abc"))]
    [x : String (deref bx).a]
    [r (& (deref bx).b)]
    (+ (string.string-length x) (string.string-length r))))