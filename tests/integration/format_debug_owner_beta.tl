(import stdlib.format)

(defenum Item
  (Empty)
  (Full i64))

(unsafe
  (define (debug
    [item : (& Item)]
    [sink : (&mut sink format.Formatter)]
    [context : format.DebugContext]) : format.FormatResult
    (match item
      [(Empty)
        (let
          [builder (format.debug-variant sink context "Empty")]
          (format.debug-tuple-finish builder))]
      [(Full value)
        (let
          [builder (format.debug-variant sink context "Full")]
          (format.debug-tuple-entry! (&mut builder) value)
          (format.debug-tuple-finish builder))])))