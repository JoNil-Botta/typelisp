(import stdlib.format)

(define (main) : i64
  (let
    [context
      (format.DebugContext
        (format.DebugOptions
          (format.FormatOptions ' ' 0 0 false false 0 false 0)
          format.DebugDecimal)
        1
        0
        false)]
    (format.format-debug-at! i64 0 42 context 0)
    0))