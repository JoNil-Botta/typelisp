(import stdlib.format)

(defstruct Item
  (value i64))

(define (debug
  [_item : (& Item)]
  [_sink : (& format.Formatter)]
  [_context : format.DebugContext]) : format.FormatResult
  FormatOk)

(define (main) : i64
  (format.format "{:?}" (Item 1))
  0)