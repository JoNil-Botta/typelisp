(import stdlib.comptime)

(defenum Color
  (red)
  (Green))

(define (color-num [color : Color]) : i64
  (match color
    [(red) 42]
    [(Green) 7]))

(defmacro (let-color [name : Expr] [init : Expr] [body : Expr]) : Color
  (match name
    [(comptime.Expr.Var binder) (comptime.expr-let-scope binder init body)]
    [_ (comptime.comptime-error "expected binder")]))

(defmacro (computed-name) : i64
  `(color-num (let-color red Color.Green ,(comptime.expr-var "red"))))

(defmacro (variant-name [caller : Expr]) : i64
  `(+ (color-num (let-color red Color.Green red)) (color-num red) ,caller))

(define count : i64
  11)

(defmacro (let-number [name : Expr] [init : Expr] [body : Expr]) : i64
  (match name
    [(comptime.Expr.Var binder) (comptime.expr-let-scope binder init body)]
    [_ (comptime.comptime-error "expected binder")]))

(defmacro (value-name) : i64
  `(+ (let-number count (cast 2 : i64) count) count))

(defmacro (any? [spec : Expr] [init : Expr] [body : Expr]) : i64
  (match spec
    [(comptime.Expr.Call head _)
      (match head
        [(comptime.Expr.Var binder) (comptime.expr-let-scope binder init body)]
        [_ (comptime.comptime-error "expected call head")])]
    [_ (comptime.comptime-error "expected call")]))

(defmacro (prelude-spelled) : i64
  `(any? (array-length)
    (lambda ([array : (Array i64 3)]) : i64
      42)
    (array-length (make-array i64 3))))

(defmacro (binder-first) : i64
  `(+
    (let-number array-length (cast 1 : i64) array-length)
    (array-length (make-array i64 3))))

(defmacro (builtin-first) : i64
  `(+
    (array-length (make-array i64 3))
    (let-number array-length (cast 1 : i64) array-length)))

(defmacro (string-size) : i64
  `(string-length "abc"))

(defmacro (computed-count) : i64
  (comptime.expr-var "count"))

(defmacro (nearest-count) : i64
  `(let-number
    count
    (cast 2 : i64)
    (let
      [count : i64 8]
      (computed-count))))

(defmacro (lambda-number [name : Expr] [body : Expr]) : Expr
  (match name
    [(comptime.Expr.Var binder) (comptime.expr-lambda1 binder (type i64) body)]
    [_ (comptime.comptime-error "expected binder")]))

(defmacro (value-lambda) : i64
  `((lambda-number count count) 17))

(defmacro (match-number [name : Expr] [init : Expr] [body : Expr]) : i64
  (match name
    [(comptime.Expr.Var binder)
      (comptime.expr-match
        init
        (comptime.match-arm-list-cons
          (comptime.match-arm (comptime.pattern-binding binder) body)
          (comptime.match-arm-list-empty)))]
    [_ (comptime.comptime-error "expected binder")]))

(defmacro (value-pattern) : i64
  `(match-number count (cast 19 : i64) count))

(defmacro (declared-count [T : type]) : i64
  `(let-number
    count
    (cast 2 : i64)
    (+ count ,(comptime.module-value-expr (type-nominal-module T) "count"))))