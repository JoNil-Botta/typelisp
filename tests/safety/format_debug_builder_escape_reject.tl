(import stdlib.format)

(define (write-nothing [_context : i64] [_data : String]) : i64
  0)

(define (escape [context : format.DebugContext]) : format.FormatResult
  (let
    [builder
      (let
        [formatter (format.formatter-writer 0 write-nothing)]
        (format.debug-list (&mut formatter) context))]
    (format.debug-list-finish builder)))

(define (main) : i64
  0)