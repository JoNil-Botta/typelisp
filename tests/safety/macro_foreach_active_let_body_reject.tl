;: #11395: an identity macro around the let body of foreach_active_outside_reject
;: must not hide the foreach-active from the SPMD scope check (E0214).
(defmacro (id [e : Expr]) : Expr
  e)

(define (main) : i64
  (let
    [t : i64 0]
    (id
      (begin
        (foreach-active [lane : i64] (set! t 1))
        t))))