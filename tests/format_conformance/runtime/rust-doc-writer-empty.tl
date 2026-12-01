(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (let
    [writer (byte_buf.with-capacity 1)]
    (match (format.writeln! writer)
      [(FormatErr _) (return 1)]
      [(FormatOk) (io.stdout-write (byte_buf.as-bytes (& writer)))]))
  0)