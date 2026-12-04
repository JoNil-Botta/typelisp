(import stdlib.comptime)
(import stdlib.format)

(defstruct Point
  (n i64))

(defmacro (bad-root [T : type]) : Module
  (let
    [name : Expr
      (comptime.expr-var
        (comptime.string-append "stdlib.debug.generated." (type-key T)))]
    `(begin
      (module ,name)
      (import stdlib.format)
      (define (debug-root
        [value : (& ,T)]
        [sink : (& stdlib.format.Formatter)]
        [ctx : stdlib.format.DebugContext]) : stdlib.format.FormatResult
        (stdlib.format.formatter-result sink)))))

(import (bad-root Point) as wrong)

(define (main) : i64
  (format.format "{:?}" (Point 1))
  0)