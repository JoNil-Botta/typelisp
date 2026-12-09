;; `typed-id` moves the `&mut` of a by-value place into a `let` initializer:
;; the hand form's E0207 still applies (#10965).
(import stdlib.comptime)

(defmacro (typed-id [e : Expr]) : Expr
  (let
    [t (comptime.expr-type e)]
    e))

(defstruct Counter
  (n i64))

(define (main) : i64
  (let
    [c (Counter 41)]
    (let
      [r (typed-id (&mut c))]
      (set! r.n 42))
    c.n))