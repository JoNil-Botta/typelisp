;; #7863 metamorphic macro corpus: a macro moves a user expression through its own temporary of a user name (hygiene);
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-tmp [e : Expr]) : Expr
  `(let
    [m ,e]
    m))

(defenum Msg
  (Text String)
  (Num i64))

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (size [m : (& Msg)]) : i64
  (c200-tmp
    (match m
      [(Text s) 1]
      [(Num n) n])))

(define (main) : i64
  (let
    [m (Msg.Text (string.copy "hello"))]
    [a
      (match m
        [(Text s) (take s)]
        [(Num n) n])]
    (+ a (size (& m)))))