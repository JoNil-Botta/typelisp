;; #7863 metamorphic macro corpus: a helper's parameter type is the comptime type operand `T`;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(defstruct Pair
  (a String)
  (b String))

(define (take [comptime T : type] [s : T]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (let
    [p (Pair (string.copy "abc") (string.copy "defgh"))]
    [n (take (type String) p.a)]
    (+ n (take (type String) p.a))))