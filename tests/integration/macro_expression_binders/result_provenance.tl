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

(defmacro (write-count [value : Expr]) : Expr
  (comptime.expr-set-var "count" value))

(defmacro (first-value [values : Expr ...]) : Expr
  (comptime.expr-list-nth values 0))

(defmacro (defer [_bindings : ExprBindingClause ...] [body : Expr ...]) : Expr
  `(begin
    ,@body))

(defmacro (make-deferred) : Expr
  `(defer [ignored 9] ,(comptime.expr-var "count")))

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
    [clause
      (cond
        [true
          1
          (pending-count)]
        [else 0])]
    [selected (first-value (forward (pending-count)) 99)]
    [dropped (first-value 3 (pending-count))]
    [deferred (make-deferred)]
    [written
      (let
        [count : i64 1]
        (splice-values (write-count 17) count))]
    [discarded (discard-pending)]
    [plain (arithmetic)]
    [plain-forwarded (forward count)]
    (if (and
      (= direct 7)
      (= forwarded 8)
      (= spliced 7)
      (= clause 7)
      (= selected 8)
      (= dropped 3)
      (= deferred 7)
      (= written 17)
      (= discarded 5)
      (= plain 5)
      (= plain-forwarded 8))
      42
      1)))