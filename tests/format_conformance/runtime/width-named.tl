(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "[{name:width$}]"
        (format.named name "x")
        (format.named width (cast 4 : i64))))))