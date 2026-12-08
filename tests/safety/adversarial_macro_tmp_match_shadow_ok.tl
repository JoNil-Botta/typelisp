;; #7863 metamorphic macro corpus: a macro moves a user expression through its own temporary of a user name (hygiene);
;; the program must be accepted.
(defmacro (c200-tmp [e : Expr]) : Expr
  `(let
    [x ,e]
    x))

(defenum Opt
  (Some i64)
  (None))

(define (main) : i64
  (let
    [x : i64 100]
    [o (Opt.Some 7)]
    (+
      (c200-tmp
        (match o
          [(Some x) x]
          [(None) 0]))
      x)))