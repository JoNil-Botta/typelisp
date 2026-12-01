(import stdlib.format)

(defstruct Item
  (value i64))

(unsafe
  (define (debug
    [_item : (& Item)]
    [sink : (&mut sink format.Formatter)]
    [_context : format.DebugContext]) : format.FormatResult
    (format.formatter-result sink)))

(define (write-nothing [_context : i64] [_data : String]) : i64
  0)

(define (main) : i64
  (let
    [sink (format.formatter-writer 0 write-nothing)]
    [view (&mut sink)]
    [options
      (format.DebugOptions
        (format.FormatOptions ' ' 0 0 false false 0 false 0)
        format.DebugDecimal)]
    [context (format.DebugContext options 0 0 false)]
    [builder (format.debug-list view context)]
    (format.debug-list-entry! (&mut builder) (Item 1))
    (format.debug-list-finish builder)
    0))