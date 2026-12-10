;; `typed-id` returns a lambda capturing a reference past the borrow: the hand
;; form's E0205 still applies (#10965).
(import stdlib.comptime)

(defmacro (typed-id [e : Expr]) : Expr
  (let
    [t (comptime.expr-type e)]
    e))

(defstruct S
  (n i64))

(define (mk [x : (& S)]) : (-> i64)
  (typed-id
    (lambda () : i64
      x.n)))

(define (main) : i64
  (let
    [s (S 8)]
    [f : (-> i64) (mk (& s))]
    (f)))