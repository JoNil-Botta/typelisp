(define (loaded-choice [flag : bool]) : i64
  (cond [flag 45] [else (session-value 46)]))

(defmacro (loaded-value [value : comptime.Expr]) : comptime.Expr
  value)