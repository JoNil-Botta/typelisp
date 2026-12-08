(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "[{:#010x}][{:#06b}][{:#08o}][{:+#010X}][{:#04x}][{:#03b}]\n"
        42
        5
        8
        255
        255
        5))))