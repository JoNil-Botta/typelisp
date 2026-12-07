;; #7863 metamorphic macro corpus: a macro moves a user expression through its own temporary of a user name (hygiene);
;; the program must be rejected (E0207) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-tmp [e : Expr]) : Expr
  `(let
    [r ,e]
    r))

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (c200-tmp
    (let
      [s (string.copy "abc")]
      [r (& s)]
      [n (take s)]
      (+ n (string.string-length r)))))