(import stdlib.format)

(define (twice
  [formatter : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : unit
  (let
    [builder (format.debug-list formatter context)]
    (format.debug-list-finish builder)
    (format.debug-list-finish builder)
    unit))

(define (main) : i64
  0)