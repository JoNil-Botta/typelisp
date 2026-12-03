(import stdlib.comptime)
(import stdlib.format)

(defstruct Point
  (n i64))

(defmacro (bad-root [T : type]) : Module
  (let
    [name
      (comptime.expr-var
        (comptime.string-append "stdlib.debug.generated." (type-key T)))]
    `(begin
      (module ,name)
      (import stdlib.format)
      (define (debug-root
        [_value : (& i64)]
        [sink : (&mut stdlib.format.Formatter)]
        [_ctx : stdlib.format.DebugContext]) : stdlib.format.FormatResult
        (stdlib.format.formatter-result sink)))))

(import (bad-root (type (& a Point))) as wrong)

(define (show [p : (& a Point)]) : String
  (format.format "{:?}" p))

(define (main) : i64
  0)