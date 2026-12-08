;; #10871: CTFE fuel exhaustion at a node with no span of its own is located at
;; the innermost spanned form around it, not at 1:1 of this file.
(defmacro (spin) : Expr
  (begin
    (while true
      unit)
    `0))

(define (main) : i64
  (spin))