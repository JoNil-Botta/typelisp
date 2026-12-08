;; CTFE evaluates an integer expression nested 1600 levels deep in linear time:
;; each operator reads its operands' static types from their evaluation instead
;; of re-walking their syntax.
(defmacro (deep-nest) : Expr
  (let
    [acc : Expr `1]
    [i : i64 0]
    (begin
      (while (< i 1600)
        (set!
          acc
          `(+
            (let
              [y : i64 1]
              (+ ,acc y))
            x))
        (set! i (+ i 1)))
      `(comptime
        (let
          [x : i64 1]
          ,acc)))))

(define (main) : i64
  (if (= (deep-nest) 3201)
    42
    1))