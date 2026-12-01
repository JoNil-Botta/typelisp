(import stdlib.format)

(defenum Item
  (Empty))

(unsafe
  (define (debug
    [_item : (& Item)]
    [sink : (&mut sink format.Formatter)]
    [_context : format.DebugContext]) : format.FormatResult
    (format.formatter-result sink)))

(define (main) : i64
  (format.format "{:?}" (Item.Empty))
  0)