(import stdlib.format)

(define (overlap
  [formatter : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-list formatter context)]
    (format.formatter-write-string! formatter "outside the live builder")
    (format.debug-list-finish builder)))

(define (main) : i64
  0)