(import stdlib.arena)

(defmacro (resource [init : Expr] [value : Expr] [cleanup : Expr]) : Expr
  `(with ([held ,init ,cleanup]) (+ held ,value)))

(defmacro (resource-module) : Module
  `(begin
    (module fixture.generated)
    (define (release [value : i64]) : unit
      (if (= value 1)
        unit
        unit))
    (define (answer [held : i64]) : i64
      (with ([local-held held release]) (+ local-held 1)))))

(defmacro (resource-splice [cleanup : Expr] [body : Expr ...]) : Expr
  `(with ([x 1 ,cleanup]) ,@body))

(defmacro (resource-body [cleanup : Expr]) : Expr
  `(with ([x 1 ,cleanup]) x (+ x 1)))

(defmacro (in-arena-decls) : Decls
  `(define (arena-answer [scope : arena.Arena] [value : i64]) : i64
    (in-arena scope (+ value 1))))

(defmacro (with-arena-value [value : Expr]) : Expr
  `(with-arena r ,value))

(defmacro (with-scratch-value [value : Expr]) : Expr
  `(with-scratch ,value))

(defmacro (with-escape-value [scope : Expr] [value : Expr]) : Expr
  `(with-escape ,scope ,value))

(defmacro (while-value [limit : Expr]) : Expr
  `(let
    [i : i64 0]
    [sum : i64 0]
    (while true
      (set! i (+ i 1))
      (if (> i ,limit)
        (break)
        (if (= (% i 2) 0)
          (continue)
          (set! sum (+ sum i)))))
    sum))

(defmacro (comptime-value [value : Expr]) : Expr
  `(comptime (+ ,value 1)))

(defmacro (lambda-value [value : Expr]) : Expr
  `(let
    [apply-value
      (lambda ([x : i64]) : i64
        (+ x 2))]
    (apply-value ,value)))

(defmacro (foreach-value [out : Expr] [limit : Expr]) : Expr
  `(foreach ([i : i64 0 ,limit]) (set! (array-ref ,out i) i)))

(defmacro (foreach-two [out : Expr]) : Expr
  `(let
    [y0 : i64 0]
    [y1 : i64 2]
    [x0 : i64 0]
    [x1 : i64 3]
    (foreach
      ([y : i64 y0 y1] [x : i64 x0 x1])
      (set! (array-ref ,out (+ (* (- y y0) (- x1 x0)) (- x x0))) (+ (* y 3) x)))))

(defmacro (active-value [body : Expr]) : Expr
  `(foreach ([i : i64 0 3]) (foreach-active [lane : i64] ,body)))

(defmacro (lane [total : Expr]) : Expr
  `(foreach
    ([i : i64 0 3])
    (foreach-active [lane : i64] (set! ,total (+ ,total (lane-value i))))))

(defmacro (reduce-value [limit : Expr]) : Expr
  `(spmd-reduce sum ([i : i64 0 ,limit]) 0 i))

(defmacro (scan-value [out : Expr]) : Expr
  `(spmd-scan
    sum
    ([i : i64 0 3] [prefix : i64 0])
    (+ i 1)
    (set! (array-ref ,out i) prefix)))

(defmacro (compact-value [out : Expr]) : Expr
  `(spmd-compact
    ([i : i64 0 4] [slot : i64 0])
    (= (% i 2) 1)
    (set! (array-ref ,out slot) i)))

;; The binders below share a name with the caller's operand, which must keep
;; its own binding through both routes.
(defmacro (foreach-capture [out : Expr] [value : Expr]) : Expr
  `(foreach ([i : i64 0 3]) (set! (array-ref ,out i) ,value)))

(defmacro (with-arena-capture [value : Expr]) : Expr
  `(with-arena r (+ ,value 2)))

(defmacro (broadcast-value [out : Expr] [xs : Expr]) : Expr
  `(foreach
    ([i : i64 0 4])
    (set!
      (array-ref ,out i)
      (+
        (spmd-broadcast (array-ref ,xs i) 0)
        (spmd-shuffle (array-ref ,xs i) (- i i))))))