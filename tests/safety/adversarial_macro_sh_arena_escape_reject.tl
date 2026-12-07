;; #7863 metamorphic macro corpus: a macro wraps a user expression in its own binder of the same printed name (hygiene);
;; the program must be rejected (E0205) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-sh [e : Expr]) : Expr
  `(let
    [out : i64 999]
    ,e))

(define (main) : i64
  (c200-sh
    (let
      [out (with-arena r (string.copy "abcde"))]
      (string.string-length (& out)))))