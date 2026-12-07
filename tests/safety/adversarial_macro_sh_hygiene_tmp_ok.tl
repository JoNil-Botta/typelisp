;; #7863 metamorphic macro corpus: a macro wraps a user expression in its own binder of the same printed name (hygiene);
;; the program must be accepted.
(defmacro (c200-sh [e : Expr]) : Expr
  `(let
    [tmp : i64 999]
    ,e))

(define (main) : i64
  (c200-sh
    (let
      [tmp : i64 40]
      [x : i64 2]
      (+ tmp x))))