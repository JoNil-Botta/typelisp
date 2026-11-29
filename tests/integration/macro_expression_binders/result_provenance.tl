(import stdlib.comptime)

(define count : i64
  30)

(defmacro (pending-count) : i64
  (comptime.expr-var "count"))

(defmacro (forward [value : Expr]) : Expr
  `(+ 1 ,value))

(defmacro (splice-values [values : Expr ...]) : Expr
  `(begin
    ,@values))

(defmacro (discard-pending) : i64
  (let
    [_unused : Expr (comptime.expr-var "count")]
    `(+ 2 3)))

(defmacro (arithmetic) : i64
  `(+ 2 3))

(define (main) : i64
  (let
    [count : i64 7]
    [direct (pending-count)]
    [forwarded (forward (pending-count))]
    [spliced (splice-values 1 (pending-count))]
    [discarded (discard-pending)]
    [plain (arithmetic)]
    [plain-forwarded (forward count)]
    (if (and
      (= direct 7)
      (= forwarded 8)
      (= spliced 7)
      (= discarded 5)
      (= plain 5)
      (= plain-forwarded 8))
      42
      1)))