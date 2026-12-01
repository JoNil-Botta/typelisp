(import stdlib.format)

(define (identity [value : i64]) : i64
  value)

(define (main) : i64
  (let
    [formatter
      (format.formatter-writer 0 format.formatter-unreachable-write-raw)]
    [context
      (format.DebugContext
        (format.DebugOptions
          (format.FormatOptions ' ' 0 0 false false 0 false 0)
          format.DebugDecimal)
        1
        0
        false)]
    [builder (format.debug-list (&mut formatter) context)]
    [pair (tuple identity (tuple 42))]
    (format.debug-list-entry! (&mut builder) pair)
    0))