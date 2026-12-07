;; #7863 metamorphic macro corpus: a macro wraps a user expression in its own binder of the same printed name (hygiene);
;; the program must be accepted.
(defmacro (c200-sh [e : Expr]) : Expr
  `(let
    [x : i64 999]
    ,e))

(define (main) : i64
  (c200-sh
    (let
      [x : i64 3]
      [f
        (lambda ([x : i64]) : i64
          (* x 10))]
      (+ (f 4) x))))