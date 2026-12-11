;: #11395 sibling: lane-value behind a macro outside foreach-active is rejected (E0214).
(defmacro (id [e : Expr]) : Expr
  e)

(define (main) : i64
  (let
    [x : i64 0]
    (id (lane-value x))))