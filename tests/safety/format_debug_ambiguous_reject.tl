(import stdlib.format)

(defstruct Item
  (value i64))

(define (debug
  [_item : (& Item)]
  [sink : (&mut sink format.Formatter)]
  [_context : format.DebugContext]) : format.FormatResult
  (format.formatter-result sink))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Item
  [_item : (& Item)]
  [sink : (&mut sink format.Formatter)]
  [_context : format.DebugContext]) : format.FormatResult
  (format.formatter-result sink))

(define (main) : i64
  (format.format "{:?}" (Item 1))
  0)