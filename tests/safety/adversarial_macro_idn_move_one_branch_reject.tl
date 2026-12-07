;; #7863 metamorphic macro corpus: one expression goes through two nested identity macros;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-idm [e : Expr]) : Expr
  e)

(defmacro (c200-idn [e : Expr]) : Expr
  `(c200-idm ,e))

(define (take [s : String]) : i64
  (c200-idn (string.string-length (& s))))

(define (main) : i64
  (let
    [s (string.copy "abcd")]
    [flag : bool true]
    [n
      (if flag
        (take s)
        0)]
    (+ n (take s))))