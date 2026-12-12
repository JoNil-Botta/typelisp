(import decoy as d)
(import variants as v)

(defenum Other
  (Green)
  (Red))

(defmacro (green) : Expr
  `Green)

(define (main) : i64
  (let
    [x (green)]
    ;; lint-allow: local-name-case -- same spelling as the imported constructor.
    [Empty : i64 77]
    ;; lint-allow: local-name-case -- the splice remains a caller expression.
    [Fail : i64 42]
    (match x
      [Green unit]
      [Red (return 1)])
    (when (!= d.Green Empty) (return 2))
    (when (!= (v.read (v.blank)) 42) (return 3))
    (when (!= (v.read (v.nothing)) 42) (return 4))
    (v.read (v.failure Fail))))