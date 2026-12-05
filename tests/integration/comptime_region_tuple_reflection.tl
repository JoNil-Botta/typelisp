;; A tuple made inside `with-arena` is typed `(in scratch (Tuple ...))`. Tuple
;; reflection describes the tuple beneath that region tag, as struct field
;; reflection does, while `type-kind` still names the tag. Refs #10780.
(import stdlib.comptime)
(import stdlib.io)

(defmacro (second-element-kind [probes : Expr]) : Expr
  (let
    [types : Expr (comptime.expr-type probes)]
    (comptime.expr-string
      (comptime.string-append
        (type-kind types)
        (comptime.string-append
          "/"
          (comptime.string-append
            (type-kind (tuple-element-type types 1))
            (if (= (tuple-element-count types) 2)
              "/2"
              "/?")))))))

(define (main) : i64
  (with-arena
    scratch
    (let
      [x : bool true]
      [n : i64 7]
      (io.println (second-element-kind (tuple 0 x)))
      (io.println (second-element-kind (tuple x n)))
      0)))