;; #7863 metamorphic macro corpus: a helper's parameter type is the comptime type operand `T`;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (f [comptime T : type] [s : T]) : String
  (begin
    (take s)
    s))

(define (main) : i64
  (take (f (type String) (string.copy "ab"))))