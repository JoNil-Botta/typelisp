(import stdlib.comptime)
(import stdlib.format)

;; Simulate a hand-authored registration with an exact unsafe root signature.
(defmacro (unsafe-registration [T : type] [marker : Expr]) : Module
  (let
    [owner
      (comptime.expr-var
        (comptime.string-append "stdlib.debug.generated." (type-key T)))]
    `(begin
      (module ,owner)
      (import stdlib.format)
      ,marker
      (unsafe
        (define (debug-root
          [value : (& value ,T)]
          [sink : (&mut sink stdlib.format.Formatter)]
          [context : stdlib.format.DebugContext]) : stdlib.format.FormatResult
          (stdlib.format.formatter-result sink))))))