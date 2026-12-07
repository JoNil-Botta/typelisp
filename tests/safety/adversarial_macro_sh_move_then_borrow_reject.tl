;; #7863 metamorphic macro corpus: a macro wraps a user expression in its own binder of the same printed name (hygiene);
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-sh [e : Expr]) : Expr
  `(let
    [s : i64 999]
    ,e))

(define (take [s : String]) : i64
  (c200-sh (string.string-length (& s))))

(define (main) : i64
  (let
    [s (string.copy "abcd")]
    [n (take s)]
    (+ n (string.string-length (& s)))))