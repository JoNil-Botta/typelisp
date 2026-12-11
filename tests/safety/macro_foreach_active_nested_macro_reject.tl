;: #11395: nested macro expansions are checked as the code they expand to.
(defmacro (id [e : Expr]) : Expr
  e)

(defmacro (twice-id [e : Expr]) : Expr
  `(id (id ,e)))

(define (main) : i64
  (let
    [t : i64 0]
    (twice-id
      (begin
        (id (foreach-active [lane : i64] (set! t 1)))
        t))))