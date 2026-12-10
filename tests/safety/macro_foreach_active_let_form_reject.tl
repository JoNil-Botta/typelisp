;: #11395: a macro that produces the whole let, foreach-active included, is
;: checked like the hand-written let.
(defmacro (outside-active) : Expr
  `(let
    [t : i64 0]
    (begin
      (foreach-active [lane : i64] (set! t 1))
      t)))

(define (main) : i64
  (outside-active))