;; #7863 metamorphic macro corpus: a borrow is built by `comptime.expr-borrow` / `comptime.expr-mut-borrow`;
;; the program must be rejected (E0207) exactly like the hand-written form.
(import stdlib.comptime)

(defmacro (c200-mbor [p : Expr]) : Expr
  (comptime.expr-mut-borrow p))

(defstruct Counter
  (n i64))

(define (main) : i64
  (let
    [c (Counter 4)]
    [m (c200-mbor c)]
    [v c.n]
    (set! m.n 9)
    v))