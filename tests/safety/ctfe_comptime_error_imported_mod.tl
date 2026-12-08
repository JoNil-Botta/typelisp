;; Helper module for ctfe_comptime_error_imported_reject (#7946).
(import stdlib.comptime)

(defmacro (refuse [value : comptime.Expr]) : comptime.Expr
  (comptime.comptime-error "refuse: rejected"))