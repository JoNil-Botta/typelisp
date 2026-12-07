;; #7863 metamorphic macro corpus: a macro moves a user expression through its own temporary of a user name (hygiene);
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-tmp [e : Expr]) : Expr
  `(let
    [s ,e]
    s))

(defstruct Named
  (name String)
  (id i64))

(define (main) : i64
  (let
    [s (string.copy "hello")]
    [p (Named s 7)]
    (+ p.id (string.string-length (c200-tmp (& s))))))