;; #7863 metamorphic macro corpus: the body comes from a macro whose expansion calls a second macro (nested expansion);
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-gen1) : Expr
  `(begin
    (let
      [s (string.copy "abcd")]
      [f
        (lambda () : i64
          (string.string-length (& s)))]
      (+ (f) (string.string-length (& s))))))

(defmacro (c200-gen2) : Expr
  `(c200-idm (c200-gen1)))

(defmacro (c200-idm [e : Expr]) : Expr
  e)

(define (main) : i64
  (c200-gen2))