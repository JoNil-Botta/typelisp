(import stdlib.format)

(defstruct Item
  (value i64))

(define (debug
  [_item : (& Item)]
  [_formatter : (& format.Formatter)]
  [_context : format.DebugContext]) : format.FormatResult
  FormatOk)

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Item
  [_item : (& Item)]
  [formatter : (&mut format.Formatter)]
  [_context : format.DebugContext]) : format.FormatResult
  (format.formatter-result formatter))

(define (main) : i64
  (format.format "{:?}" (Item 1))
  0)