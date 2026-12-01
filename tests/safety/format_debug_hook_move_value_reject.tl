(import stdlib.format)

(defstruct Item
  (value String))

(define (consume [_item : Item]) : unit
  unit)

(define (debug
  [item : (& Item)]
  [sink : (&mut sink format.Formatter)]
  [_context : format.DebugContext]) : format.FormatResult
  (consume (deref item))
  (format.formatter-result sink))

(define (main) : i64
  0)