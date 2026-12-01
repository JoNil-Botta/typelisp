(import stdlib.format)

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
    [args (format.args "{}" (cast 42 : i64))]
    [pair (tuple (tuple-ref args 0) (tuple (cast 42 : u64)))]
    (format.debug-list-entry! (&mut builder) pair)
    0))