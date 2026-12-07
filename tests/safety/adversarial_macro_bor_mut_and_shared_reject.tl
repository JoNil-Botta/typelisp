;; #7863 metamorphic macro corpus: a borrow is built by `comptime.expr-borrow` / `comptime.expr-mut-borrow`;
;; the program must be rejected (E0207) exactly like the hand-written form.
(import stdlib.comptime)

(defmacro (c200-bor [p : Expr]) : Expr
  (comptime.expr-borrow p))

(defstruct Counter
  (n i64))

(define (both [a : (&mut Counter)] [b : (& Counter)]) : i64
  (begin
    (set! a.n (+ a.n b.n))
    a.n))

(define (main) : i64
  (let
    [c (Counter 4)]
    (both (&mut c) (c200-bor c))))